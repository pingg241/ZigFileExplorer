//! 主窗口：状态、输入、绘制。
//!
//! 设计要点：
//!   * 虚拟列表：只为屏幕上可见的几十行生成文本和绘制命令，100 万个条目和 100 个条目一样流畅。
//!   * UI 线程不做磁盘 I/O；扫描和首次排序都在后台线程（见 loader.zig）。
//!   * 不用 Shell 命名空间（IShellFolder / IShellItem / 属性系统 / 图标覆盖层 / 缩略图处理程序），
//!     这些才是系统资源管理器慢的主要原因。
//!   * 外观按 Windows 11 的样子画：跟随系统深浅色、标题栏与工具栏同色、圆角悬停/选中态、
//!     细滚动条、平滑滚动。全部是 Direct2D 矢量绘制，每帧只有几百个绘制命令。

const std = @import("std");
const core = @import("core");
const win32 = @import("../platform/win/win32.zig");
const d2d = @import("../platform/win/d2d.zig");
const dwrite = @import("../platform/win/dwrite.zig");
const dirscan = @import("../platform/win/dirscan.zig");
const loader_mod = @import("loader.zig");
const theme = @import("theme.zig");

const entries = core.entries;
const Allocator = std.mem.Allocator;
const L = std.unicode.utf8ToUtf16LeStringLiteral;
const ntdll = std.os.windows.ntdll;

const App = @This();

// ---- 布局（DIP，1/96 英寸）
const toolbar_h: f32 = 48;
const header_h: f32 = 32;
const row_h: f32 = 28;
const status_h: f32 = 28;
const pad: f32 = 12;
const icon_slot: f32 = 28;
const col_date_w: f32 = 160;
const col_size_w: f32 = 110;
/// 右侧为滚动条保留的宽度（滚动条本身只有 3~7 DIP，悬停时变粗）。
const scroll_area_w: f32 = 14;
const btn_size: f32 = 32;
const btn_gap: f32 = 4;
const btn_x0: f32 = 8;
const btn_y: f32 = (toolbar_h - btn_size) / 2;
const corner: f32 = 4;
/// 平滑滚动的时间常数（秒）：大约 3 倍时间常数后到位。
const scroll_tau: f32 = 0.06;

/// 工具栏按钮。图标字形来自 Segoe Fluent Icons（Win11）/ Segoe MDL2 Assets（Win10），
/// 码位按 MS 文档表格核对：Back E72B、Forward E72A、Up E74A、Refresh E72C。
/// https://learn.microsoft.com/en-us/windows/uwp/style/segoe-ui-symbol-font
const Button = enum(u2) {
    back,
    forward,
    up,
    refresh,

    fn glyph(b: Button) u16 {
        return switch (b) {
            .back => 0xE72B,
            .forward => 0xE72A,
            .up => 0xE74A,
            .refresh => 0xE72C,
        };
    }

    fn rect(b: Button) d2d.RectF {
        const x = btn_x0 + @as(f32, @floatFromInt(@intFromEnum(b))) * (btn_size + btn_gap);
        return .{ .left = x, .top = btn_y, .right = x + btn_size, .bottom = btn_y + btn_size };
    }
};
const glyph_chevron_up: u16 = 0xE70E;
const glyph_chevron_down: u16 = 0xE70D;

const Column = enum { name, modified, size };

/// 鼠标下面是什么。悬停效果和点击都从这里派生。
const Hit = union(enum) {
    none,
    button: Button,
    address,
    header: Column,
    row: u32,
    scrollbar,
    list_blank,
};

const Status = union(enum) {
    idle,
    loading,
    ok: struct { elapsed_ns: u64 },
    failed: dirscan.Error,
};

gpa: Allocator,
hwnd: win32.HWND = undefined,
gfx: Gfx = undefined,
loader: loader_mod.Loader = undefined,
pal: *const theme.Palette = &theme.light,

/// 当前目录（规范化 Win32 路径）。空 = “此电脑”（驱动器列表）。
path: std.ArrayList(u16) = .empty,
back: std.ArrayList([]u16) = .empty,
forward: std.ArrayList([]u16) = .empty,

list: entries.List = .{},
sort_key: entries.SortKey = .name,
sort_dir: entries.Direction = .asc,
/// 选中的“显示行”。
sel: ?u32 = null,
/// 加载完成后要选中的名字（返回上一级时选中刚离开的文件夹，和资源管理器一致）。
select_after_load: std.ArrayList(u16) = .empty,
/// 当前显示的滚动位置和目标位置（滚轮平滑滚动时两者不同）。
scroll: f32 = 0,
scroll_target: f32 = 0,
last_frame_qpc: i64 = 0,
status: Status = .idle,

dpi: f32 = 96,
width: f32 = 0,
height: f32 = 0,
focused: bool = true,

mouse_x: f32 = -1,
mouse_y: f32 = -1,
mouse_in: bool = false,
last_hit: Hit = .none,
/// 鼠标在哪个按钮上按下（松开时还在同一个按钮上才算点击，和系统按钮一致）。
pressed: ?Button = null,
/// 拖动滚动条时，鼠标相对滑块顶部的偏移。
drag_grab: ?f32 = null,

typeahead: [64]u16 = undefined,
typeahead_len: usize = 0,
typeahead_time: u32 = 0,

pub fn create(gpa: Allocator, start_path: []const u16) !*App {
    const self = try gpa.create(App);
    errdefer gpa.destroy(self);
    self.* = .{ .gpa = gpa, .pal = theme.current() };
    self.gfx = try Gfx.init();
    errdefer self.gfx.deinit();

    const hinst: win32.HINSTANCE = @ptrCast(win32.GetModuleHandleW(null) orelse return error.NoModule);
    const class_name = L("ZigFileExplorer");
    const wc: win32.WNDCLASSEXW = .{
        .style = win32.CS_HREDRAW | win32.CS_VREDRAW | win32.CS_DBLCLKS,
        .lpfnWndProc = wndProc,
        .hInstance = hinst,
        .hCursor = win32.LoadCursorW(null, win32.IDC_ARROW),
        .lpszClassName = class_name,
    };
    if (win32.RegisterClassExW(&wc) == 0) return error.RegisterClassFailed;

    // WM_NCCREATE 里会把 self 存进 GWLP_USERDATA，并设置 self.hwnd。
    _ = win32.CreateWindowExW(
        0,
        class_name,
        L("zfe"),
        win32.WS_OVERLAPPEDWINDOW,
        win32.CW_USEDEFAULT,
        win32.CW_USEDEFAULT,
        1100,
        720,
        null,
        null,
        hinst,
        self,
    ) orelse return error.CreateWindowFailed;

    theme.applyToWindow(self.hwnd, self.pal); // 在显示之前设置，避免标题栏先白后黑
    self.loader = .{ .gpa = gpa, .hwnd = self.hwnd };
    self.dpi = @floatFromInt(win32.GetDpiForWindow(self.hwnd));
    if (self.dpi == 0) self.dpi = 96;
    self.fitToWorkArea();
    self.syncClientSize();
    try self.navigate(start_path, .no_history);
    _ = win32.ShowWindow(self.hwnd, win32.SW_SHOWDEFAULT);
    _ = win32.UpdateWindow(self.hwnd); // 立即画第一帧，避免先闪一下空白窗口
    return self;
}

/// 初始窗口 1100×720 DIP，但不超过屏幕工作区的 90%（小屏幕、高缩放时不会出界），并居中。
fn fitToWorkArea(self: *App) void {
    var wa: win32.RECT = undefined;
    if (!win32.SystemParametersInfoW(win32.SPI_GETWORKAREA, 0, &wa, 0).toBool()) return;
    const scale = self.dpi / 96.0;
    const wa_w: f32 = @floatFromInt(wa.right - wa.left);
    const wa_h: f32 = @floatFromInt(wa.bottom - wa.top);
    const w: i32 = @intFromFloat(@min(1100 * scale, wa_w * 0.9));
    const h: i32 = @intFromFloat(@min(720 * scale, wa_h * 0.9));
    const x = wa.left + @divTrunc(wa.right - wa.left - w, 2);
    const y = wa.top + @divTrunc(wa.bottom - wa.top - h, 2);
    _ = win32.SetWindowPos(self.hwnd, null, x, y, w, h, win32.SWP_NOZORDER | win32.SWP_NOACTIVATE);
}

// ======================================================================== 导航

const HistoryMode = enum { push, no_history };

fn navigate(self: *App, target: []const u16, mode: HistoryMode) !void {
    if (mode == .push) {
        try self.back.append(self.gpa, try self.gpa.dupe(u16, self.path.items));
        for (self.forward.items) |p| self.gpa.free(p);
        self.forward.clearRetainingCapacity();
    }
    self.path.clearRetainingCapacity();
    try self.path.appendSlice(self.gpa, target);
    self.updateTitle();

    if (target.len == 0) {
        self.loader.invalidate();
        try self.loadDrives();
        return;
    }
    self.status = .loading;
    _ = try self.loader.start(target, self.sort_key, self.sort_dir);
    self.invalidate();
}

fn goUp(self: *App) !void {
    if (self.path.items.len == 0) return;
    // 记下当前文件夹名，加载完上一级后选中它
    const cur = self.path.items;
    const name_start = if (std.mem.lastIndexOfScalar(u16, cur, '\\')) |i| i + 1 else 0;
    self.select_after_load.clearRetainingCapacity();
    try self.select_after_load.appendSlice(self.gpa, if (core.path.parent(cur) == null) cur[0..2] else cur[name_start..]);

    var buf: [core.path.max_len]u16 = undefined;
    const up = core.path.parent(cur) orelse &[_]u16{};
    @memcpy(buf[0..up.len], up);
    try self.navigate(buf[0..up.len], .push);
}

fn goBack(self: *App) !void {
    const p = self.back.pop() orelse return;
    defer self.gpa.free(p);
    try self.forward.append(self.gpa, try self.gpa.dupe(u16, self.path.items));
    try self.navigate(p, .no_history);
}

fn goForward(self: *App) !void {
    const p = self.forward.pop() orelse return;
    defer self.gpa.free(p);
    try self.back.append(self.gpa, try self.gpa.dupe(u16, self.path.items));
    try self.navigate(p, .no_history);
}

fn refresh(self: *App) !void {
    if (self.sel) |row| {
        self.select_after_load.clearRetainingCapacity();
        try self.select_after_load.appendSlice(self.gpa, self.list.name(self.list.order.items[row]));
    }
    var buf: [core.path.max_len]u16 = undefined;
    const p = buf[0..self.path.items.len];
    @memcpy(p, self.path.items);
    try self.navigate(p, .no_history);
}

fn buttonEnabled(self: *const App, b: Button) bool {
    return switch (b) {
        .back => self.back.items.len > 0,
        .forward => self.forward.items.len > 0,
        .up, .refresh => self.path.items.len > 0,
    };
}

fn pressButton(self: *App, b: Button) !void {
    if (!self.buttonEnabled(b)) return;
    switch (b) {
        .back => try self.goBack(),
        .forward => try self.goForward(),
        .up => try self.goUp(),
        .refresh => try self.refresh(),
    }
}

/// 打开选中项：文件夹进入，文件交给系统文件关联（ShellExecuteW）。
fn openSelected(self: *App) !void {
    const row = self.sel orelse return;
    const idx = self.list.order.items[row];
    const name = self.list.name(idx);
    const attrs = self.list.items.items(.attrs)[idx];

    var buf: [core.path.max_len + 1]u16 = undefined;
    if (self.path.items.len == 0) {
        // 驱动器视图：名字是 "C:"，进入 "C:\\"
        buf[0] = name[0];
        buf[1] = ':';
        buf[2] = '\\';
        try self.navigate(buf[0..3], .push);
        return;
    }
    const full = try core.path.join(buf[0..core.path.max_len], self.path.items, name);
    if (attrs.DIRECTORY) {
        try self.navigate(full, .push);
    } else {
        buf[full.len] = 0;
        const z: [*:0]const u16 = buf[0..full.len :0];
        // 返回值 > 32 表示成功（shellapi.h 文档约定）
        _ = win32.ShellExecuteW(self.hwnd, null, z, null, null, win32.SW_SHOWNORMAL);
    }
}

fn loadDrives(self: *App) !void {
    self.list.deinit(self.gpa);
    self.list = .{};
    const mask = win32.GetLogicalDrives();
    var letter: u5 = 0;
    while (true) : (letter += 1) {
        if (mask & (@as(u32, 1) << letter) != 0) {
            const name = [_]u16{ 'A' + @as(u16, letter), ':' };
            try self.list.append(self.gpa, &name, .{ .attrs = .{ .DIRECTORY = true }, .size = 0, .mtime = 0 });
        }
        if (letter == 25) break;
    }
    try self.list.sort(self.gpa, .name, .asc);
    self.status = .idle;
    self.sel = if (self.list.len() > 0) 0 else null;
    self.applySelectAfterLoad();
    self.jumpTo(0);
    self.invalidate();
}

fn onScanDone(self: *App, r: *loader_mod.Result) void {
    if (!self.loader.isCurrent(r.gen)) {
        r.destroy(self.gpa);
        return;
    }
    defer r.destroy(self.gpa);
    if (r.err) |e| {
        if (e == error.Canceled) return;
        self.status = .{ .failed = e };
        self.list.deinit(self.gpa);
        self.list = .{};
        self.sel = null;
    } else {
        // 把扫描结果“偷”过来，避免拷贝；r.list 置空后再 destroy。
        self.list.deinit(self.gpa);
        self.list = r.list;
        r.list = .{};
        self.status = .{ .ok = .{ .elapsed_ns = r.elapsed_ns } };
        self.sel = if (self.list.len() > 0) 0 else null;
        // 扫描期间用户可能改了排序方式
        if (r.sort_key != self.sort_key or r.sort_dir != self.sort_dir)
            self.list.sort(self.gpa, self.sort_key, self.sort_dir) catch {};
        self.applySelectAfterLoad();
    }
    self.jumpTo(0);
    self.ensureVisible();
    self.invalidate();
}

fn applySelectAfterLoad(self: *App) void {
    defer self.select_after_load.clearRetainingCapacity();
    const want = self.select_after_load.items;
    if (want.len == 0) return;
    for (self.list.order.items, 0..) |idx, row| {
        const name = self.list.name(idx);
        if (name.len == want.len and startsWithIgnoreCase(name, want)) {
            self.sel = @intCast(row);
            return;
        }
    }
}

fn setSort(self: *App, key: entries.SortKey) void {
    if (self.sort_key == key) {
        self.sort_dir = if (self.sort_dir == .asc) .desc else .asc;
    } else {
        self.sort_key = key;
        self.sort_dir = .asc;
    }
    // 保持选中的是同一个条目
    const sel_idx: ?u32 = if (self.sel) |row| self.list.order.items[row] else null;
    self.list.sort(self.gpa, self.sort_key, self.sort_dir) catch return;
    if (sel_idx) |want| {
        self.sel = @intCast(std.mem.indexOfScalar(u32, self.list.order.items, want).?);
    }
    self.ensureVisible();
    self.invalidate();
}

fn updateTitle(self: *App) void {
    var buf: [core.path.max_len + 16]u16 = undefined;
    const prefix = L("zfe — ");
    @memcpy(buf[0..prefix.len], prefix);
    const p: []const u16 = if (self.path.items.len == 0) L("此电脑") else self.path.items;
    const n = @min(p.len, buf.len - prefix.len - 1);
    @memcpy(buf[prefix.len..][0..n], p[0..n]);
    buf[prefix.len + n] = 0;
    _ = win32.SetWindowTextW(self.hwnd, buf[0 .. prefix.len + n :0]);
}

fn onThemeMaybeChanged(self: *App) void {
    const p = theme.current();
    if (p == self.pal) return;
    self.pal = p;
    theme.applyToWindow(self.hwnd, p);
    self.invalidate();
}

// ======================================================================== 几何

fn rowCount(self: *const App) u32 {
    return @intCast(self.list.order.items.len);
}

fn listTop() f32 {
    return toolbar_h + header_h;
}

fn listHeight(self: *const App) f32 {
    return @max(0, self.height - listTop() - status_h);
}

fn contentRight(self: *const App) f32 {
    return self.width - scroll_area_w;
}

fn nameRight(self: *const App) f32 {
    return @max(pad + icon_slot + 40, self.contentRight() - col_size_w - col_date_w);
}

fn addressRect(self: *const App) d2d.RectF {
    const left = Button.refresh.rect().right + 8;
    return .{ .left = left, .top = btn_y, .right = @max(left + 40, self.width - pad), .bottom = btn_y + btn_size };
}

fn maxScroll(self: *const App) f32 {
    return @max(0, @as(f32, @floatFromInt(self.rowCount())) * row_h - self.listHeight());
}

fn clampScroll(self: *App) void {
    const m = self.maxScroll();
    self.scroll = std.math.clamp(self.scroll, 0, m);
    self.scroll_target = std.math.clamp(self.scroll_target, 0, m);
}

/// 立即跳到某个位置（键盘导航、拖动滚动条都不做动画，和系统一致）。
fn jumpTo(self: *App, y: f32) void {
    self.scroll = y;
    self.scroll_target = y;
    self.clampScroll();
}

fn ensureVisible(self: *App) void {
    const row = self.sel orelse return self.clampScroll();
    const y = @as(f32, @floatFromInt(row)) * row_h;
    var t = self.scroll_target;
    if (y < t) t = y;
    if (y + row_h > t + self.listHeight()) t = y + row_h - self.listHeight();
    self.jumpTo(t);
}

/// 滚动条滑块的位置；内容不超过一屏时返回 null。
fn thumbRect(self: *const App, wide: bool) ?d2d.RectF {
    const view_h = self.listHeight();
    const content_h = @as(f32, @floatFromInt(self.rowCount())) * row_h;
    if (content_h <= view_h or view_h <= 0) return null;
    const inset: f32 = 3;
    const track_h = view_h - 2 * inset;
    const thumb_h = @max(32, track_h * view_h / content_h);
    const ms = self.maxScroll();
    const frac = if (ms > 0) self.scroll / ms else 0;
    const top = listTop() + inset + (track_h - thumb_h) * frac;
    const w: f32 = if (wide) 7 else 3;
    const right = self.width - inset;
    return .{ .left = right - w, .top = top, .right = right, .bottom = top + thumb_h };
}

fn hitTest(self: *const App, x: f32, y: f32) Hit {
    if (x < 0 or y < 0 or x >= self.width or y >= self.height) return .none;
    if (y < toolbar_h) {
        inline for (comptime std.enums.values(Button)) |b| {
            const r = b.rect();
            if (x >= r.left and x < r.right and y >= r.top and y < r.bottom) return .{ .button = b };
        }
        const a = self.addressRect();
        if (x >= a.left and x < a.right and y >= a.top and y < a.bottom) return .address;
        return .none;
    }
    if (y < listTop()) {
        const nr = self.nameRight();
        if (x >= self.contentRight()) return .none;
        if (x >= nr + col_date_w) return .{ .header = .size };
        if (x >= nr) return .{ .header = .modified };
        return .{ .header = .name };
    }
    if (y < listTop() + self.listHeight()) {
        if (x >= self.contentRight() and self.thumbRect(false) != null) return .scrollbar;
        const row_f = (y - listTop() + self.scroll) / row_h;
        const row: u32 = @intFromFloat(@max(0, row_f));
        return if (row < self.rowCount()) .{ .row = row } else .list_blank;
    }
    return .none;
}

fn currentHit(self: *const App) Hit {
    return if (self.mouse_in) self.hitTest(self.mouse_x, self.mouse_y) else .none;
}

// ======================================================================== 选择 / 键盘

fn moveSel(self: *App, delta: i64) void {
    const n = self.rowCount();
    if (n == 0) return;
    const cur: i64 = if (self.sel) |s| s else -1;
    self.sel = @intCast(std.math.clamp(cur + delta, 0, @as(i64, n) - 1));
    self.ensureVisible();
    self.invalidate();
}

fn pageRows(self: *const App) i64 {
    return @max(1, @as(i64, @intFromFloat(self.listHeight() / row_h)) - 1);
}

/// 输入法外的“按键查找”：快速连续输入的字符组成前缀，跳到第一个匹配的条目。
fn typeAhead(self: *App, ch: u16, time: u32) void {
    if (time -% self.typeahead_time > 1000) self.typeahead_len = 0;
    self.typeahead_time = time;
    if (self.typeahead_len < self.typeahead.len) {
        self.typeahead[self.typeahead_len] = ch;
        self.typeahead_len += 1;
    }
    const prefix = self.typeahead[0..self.typeahead_len];
    const n = self.rowCount();
    if (n == 0) return;
    // 从当前位置开始找；单字符重复按时跳到下一个
    const start: u32 = if (self.sel) |s| (if (self.typeahead_len == 1) (s + 1) % n else s) else 0;
    var k: u32 = 0;
    while (k < n) : (k += 1) {
        const row = (start + k) % n;
        const name = self.list.name(self.list.order.items[row]);
        if (name.len >= prefix.len and startsWithIgnoreCase(name, prefix)) {
            self.sel = row;
            self.ensureVisible();
            self.invalidate();
            return;
        }
    }
}

fn startsWithIgnoreCase(s: []const u16, prefix: []const u16) bool {
    for (s[0..prefix.len], prefix) |a, b| {
        const fa = if (a < 128) std.ascii.toLower(@intCast(a)) else a;
        const fb = if (b < 128) std.ascii.toLower(@intCast(b)) else b;
        if (fa != fb) return false;
    }
    return true;
}

fn onKey(self: *App, vk: usize) !void {
    switch (vk) {
        win32.VK_UP => self.moveSel(-1),
        win32.VK_DOWN => self.moveSel(1),
        win32.VK_PRIOR => self.moveSel(-self.pageRows()),
        win32.VK_NEXT => self.moveSel(self.pageRows()),
        win32.VK_HOME => self.moveSel(std.math.minInt(i32)),
        win32.VK_END => self.moveSel(std.math.maxInt(i32)),
        win32.VK_RETURN => try self.openSelected(),
        win32.VK_BACK => try self.goUp(),
        win32.VK_F5 => try self.refresh(),
        else => {},
    }
}

fn onSysKey(self: *App, vk: usize) !bool {
    switch (vk) {
        win32.VK_LEFT => try self.goBack(),
        win32.VK_RIGHT => try self.goForward(),
        win32.VK_UP => try self.goUp(),
        else => return false,
    }
    return true;
}

// ======================================================================== 鼠标

/// 从窗口实际的客户区尺寸更新 DIP 宽高（创建窗口期间收到的 WM_SIZE 可能早于 DPI 确定）。
fn syncClientSize(self: *App) void {
    var rc: win32.RECT = undefined;
    if (!win32.GetClientRect(self.hwnd, &rc).toBool()) return;
    self.width = self.toDip(rc.right - rc.left);
    self.height = self.toDip(rc.bottom - rc.top);
    self.clampScroll();
}

fn toDip(self: *const App, px: anytype) f32 {
    return @as(f32, @floatFromInt(px)) * 96.0 / self.dpi;
}

fn onMouseMove(self: *App, x: f32, y: f32) void {
    if (!self.mouse_in) {
        // 要收到 WM_MOUSELEAVE 必须每次进入时重新登记
        var tme: win32.TRACKMOUSEEVENT = .{ .dwFlags = win32.TME_LEAVE, .hwndTrack = self.hwnd };
        _ = win32.TrackMouseEvent(&tme);
        self.mouse_in = true;
    }
    self.mouse_x = x;
    self.mouse_y = y;
    if (self.drag_grab) |grab| {
        self.dragThumbTo(y - grab);
        return;
    }
    // 只有悬停目标变化时才重绘，鼠标在同一行里移动不产生任何绘制
    const hit = self.hitTest(x, y);
    if (!std.meta.eql(hit, self.last_hit)) {
        self.last_hit = hit;
        self.invalidate();
    }
}

fn onMouseLeave(self: *App) void {
    self.mouse_in = false;
    self.last_hit = .none;
    self.invalidate();
}

fn dragThumbTo(self: *App, thumb_top: f32) void {
    const t = self.thumbRect(true) orelse return;
    const inset: f32 = 3;
    const track_h = self.listHeight() - 2 * inset;
    const range = track_h - (t.bottom - t.top);
    if (range <= 0) return;
    const frac = std.math.clamp((thumb_top - listTop() - inset) / range, 0, 1);
    self.jumpTo(frac * self.maxScroll());
    self.invalidate();
}

fn onMouseDown(self: *App, x: f32, y: f32) void {
    self.mouse_x = x;
    self.mouse_y = y;
    switch (self.hitTest(x, y)) {
        .button => |b| {
            if (!self.buttonEnabled(b)) return;
            self.pressed = b;
            _ = win32.SetCapture(self.hwnd);
        },
        .header => |c| self.setSort(switch (c) {
            .name => .name,
            .modified => .modified,
            .size => .size,
        }),
        .row => |row| self.sel = row,
        .scrollbar => {
            const t = self.thumbRect(true).?;
            if (y >= t.top and y < t.bottom) {
                self.drag_grab = y - t.top;
                _ = win32.SetCapture(self.hwnd);
            } else {
                // 点轨道空白处：翻一页（和系统滚动条一致）
                const page = self.listHeight() - row_h;
                self.scroll_target += if (y < t.top) -page else page;
                self.clampScroll();
                self.startScrollAnimation();
            }
        },
        .address, .list_blank, .none => {},
    }
    self.invalidate();
}

fn onMouseUp(self: *App, x: f32, y: f32) void {
    defer {
        self.pressed = null;
        self.drag_grab = null;
        _ = win32.ReleaseCapture();
        self.invalidate();
    }
    if (self.pressed) |b| {
        const hit = self.hitTest(x, y);
        if (hit == .button and hit.button == b) self.pressButton(b) catch |e| self.report(e);
    }
}

fn onWheel(self: *App, delta: i16) void {
    var lines: u32 = 3;
    _ = win32.SystemParametersInfoW(win32.SPI_GETWHEELSCROLLLINES, 0, &lines, 0);
    self.scroll_target -= @as(f32, @floatFromInt(delta)) / win32.WHEEL_DELTA * @as(f32, @floatFromInt(lines)) * row_h;
    self.clampScroll();
    self.startScrollAnimation();
}

fn startScrollAnimation(self: *App) void {
    if (self.scroll == self.scroll_target) return;
    self.last_frame_qpc = qpc();
    self.invalidate();
}

/// 每帧把 scroll 指数逼近 scroll_target（与帧率无关）。返回 true 表示还需要下一帧。
/// HwndRenderTarget 默认在 EndDraw 时等垂直同步（PRESENT_OPTIONS_NONE），
/// 所以“画完再 Invalidate”自然就是按显示器刷新率出帧，不需要定时器。
fn stepScrollAnimation(self: *App) bool {
    if (self.scroll == self.scroll_target) return false;
    const now = qpc();
    var freq: i64 = 1;
    _ = ntdll.RtlQueryPerformanceFrequency(&freq);
    const dt = std.math.clamp(@as(f32, @floatFromInt(now - self.last_frame_qpc)) / @as(f32, @floatFromInt(freq)), 0, 0.05);
    self.last_frame_qpc = now;
    const diff = self.scroll_target - self.scroll;
    if (@abs(diff) < 0.5) {
        self.scroll = self.scroll_target;
        return false;
    }
    self.scroll += diff * (1 - @exp(-dt / scroll_tau));
    return true;
}

fn qpc() i64 {
    var v: i64 = 0;
    _ = ntdll.RtlQueryPerformanceCounter(&v);
    return v;
}

fn report(self: *App, err: anyerror) void {
    // 导航失败之类的错误显示在状态栏，不弹框打断用户。
    self.status = .{ .failed = switch (err) {
        error.NameTooLong => error.NameTooLong,
        error.OutOfMemory => error.OutOfMemory,
        else => error.Unexpected,
    } };
    self.invalidate();
}

fn invalidate(self: *App) void {
    _ = win32.InvalidateRect(self.hwnd, null, .FALSE);
}

// ======================================================================== 窗口过程

fn wndProc(hwnd: win32.HWND, msg: u32, wp: win32.WPARAM, lp: win32.LPARAM) callconv(.winapi) win32.LRESULT {
    if (msg == win32.WM_NCCREATE) {
        const cs: *const win32.CREATESTRUCTW_head = @ptrFromInt(@as(usize, @bitCast(lp)));
        const self: *App = @ptrCast(@alignCast(cs.lpCreateParams.?));
        self.hwnd = hwnd;
        _ = win32.SetWindowLongPtrW(hwnd, win32.GWLP_USERDATA, @bitCast(@intFromPtr(self)));
        return win32.DefWindowProcW(hwnd, msg, wp, lp);
    }
    const ptr = win32.GetWindowLongPtrW(hwnd, win32.GWLP_USERDATA);
    if (ptr == 0) return win32.DefWindowProcW(hwnd, msg, wp, lp);
    const self: *App = @ptrFromInt(@as(usize, @bitCast(ptr)));

    switch (msg) {
        win32.WM_PAINT => {
            var ps: win32.PAINTSTRUCT = undefined;
            _ = win32.BeginPaint(hwnd, &ps);
            self.paint();
            _ = win32.EndPaint(hwnd, &ps);
            return 0;
        },
        win32.WM_ERASEBKGND => return 1, // 全部由 Direct2D 绘制，避免闪烁
        win32.WM_SIZE => {
            const w_px = win32.loword(lp);
            const h_px = win32.hiword(lp);
            self.width = self.toDip(w_px);
            self.height = self.toDip(h_px);
            if (self.gfx.rt) |rt| rt.resize(.{ .width = w_px, .height = h_px }) catch self.gfx.discardTarget();
            self.clampScroll();
            self.invalidate();
            return 0;
        },
        win32.WM_DPICHANGED => {
            self.dpi = @floatFromInt(win32.hiword(@as(isize, @bitCast(wp))));
            if (self.gfx.rt) |rt| rt.setDpi(self.dpi, self.dpi);
            const r: *const win32.RECT = @ptrFromInt(@as(usize, @bitCast(lp)));
            _ = win32.SetWindowPos(hwnd, null, r.left, r.top, r.right - r.left, r.bottom - r.top, win32.SWP_NOZORDER | win32.SWP_NOACTIVATE);
            self.syncClientSize();
            self.invalidate();
            return 0;
        },
        win32.WM_SETTINGCHANGE, win32.WM_THEMECHANGED => {
            // 用户在“设置”里切换深浅色时会广播 WM_SETTINGCHANGE；重读一次注册表很便宜
            self.onThemeMaybeChanged();
        },
        win32.WM_SETFOCUS, win32.WM_KILLFOCUS => {
            self.focused = msg == win32.WM_SETFOCUS;
            self.invalidate();
            return 0;
        },
        win32.WM_MOUSEMOVE => {
            self.onMouseMove(self.toDip(win32.xParam(lp)), self.toDip(win32.yParam(lp)));
            return 0;
        },
        win32.WM_MOUSELEAVE => {
            self.onMouseLeave();
            return 0;
        },
        win32.WM_MOUSEWHEEL => {
            self.onWheel(@bitCast(win32.hiword(@as(isize, @bitCast(wp)))));
            return 0;
        },
        win32.WM_LBUTTONDOWN => {
            self.onMouseDown(self.toDip(win32.xParam(lp)), self.toDip(win32.yParam(lp)));
            return 0;
        },
        win32.WM_LBUTTONUP => {
            self.onMouseUp(self.toDip(win32.xParam(lp)), self.toDip(win32.yParam(lp)));
            return 0;
        },
        win32.WM_CAPTURECHANGED => {
            self.pressed = null;
            self.drag_grab = null;
            self.invalidate();
            return 0;
        },
        win32.WM_LBUTTONDBLCLK => {
            const hit = self.hitTest(self.toDip(win32.xParam(lp)), self.toDip(win32.yParam(lp)));
            switch (hit) {
                .row => |row| {
                    self.sel = row;
                    self.openSelected() catch |e| self.report(e);
                },
                // 双击按钮 = 连按两次（快速后退两级）
                .button => |b| self.pressButton(b) catch |e| self.report(e),
                else => {},
            }
            return 0;
        },
        win32.WM_XBUTTONUP => {
            const which = win32.hiword(@as(isize, @bitCast(wp)));
            (if (which == win32.XBUTTON1) self.goBack() else self.goForward()) catch |e| self.report(e);
            return 1; // 文档要求处理后返回 TRUE
        },
        win32.WM_KEYDOWN => {
            self.onKey(wp) catch |e| self.report(e);
            return 0;
        },
        win32.WM_SYSKEYDOWN => {
            const handled = self.onSysKey(wp) catch |e| blk: {
                self.report(e);
                break :blk true;
            };
            if (handled) return 0;
        },
        win32.WM_CHAR => {
            const ch: u16 = @truncate(wp);
            if (ch >= 0x20 and ch != 0x7F) self.typeAhead(ch, @bitCast(win32.GetMessageTime()));
            return 0;
        },
        loader_mod.WM_SCAN_DONE => {
            self.onScanDone(@ptrFromInt(@as(usize, @bitCast(lp))));
            return 0;
        },
        win32.WM_DESTROY => {
            win32.PostQuitMessage(0);
            return 0;
        },
        else => {},
    }
    return win32.DefWindowProcW(hwnd, msg, wp, lp);
}

// ======================================================================== 绘制资源

const Gfx = struct {
    d2d: *d2d.Factory,
    dw: *dwrite.Factory,
    /// 文件名：左对齐、末尾省略号
    text: *dwrite.TextFormat,
    /// 大小列：右对齐
    text_right: *dwrite.TextFormat,
    /// 地址栏：左对齐、末尾省略号
    address: *dwrite.TextFormat,
    /// 列表中央的提示（空文件夹、出错）
    hint: *dwrite.TextFormat,
    /// 工具栏图标字形（16 DIP）与排序箭头（8 DIP），居中
    icon: ?*dwrite.TextFormat,
    icon_small: ?*dwrite.TextFormat,
    ellipsis: *dwrite.InlineObject,
    rt: ?*d2d.HwndRenderTarget = null,
    brush: ?*d2d.SolidColorBrush = null,

    fn init() !Gfx {
        const f = try d2d.Factory.create();
        errdefer f.release();
        const dw = try dwrite.Factory.create();
        errdefer dw.release();

        var locale_buf: [win32.LOCALE_NAME_MAX_LENGTH]u16 = undefined;
        const n = win32.GetUserDefaultLocaleName(&locale_buf, locale_buf.len);
        const locale: [*:0]const u16 = if (n > 0) locale_buf[0..@intCast(n - 1) :0] else L("en-us");

        // Windows 11 的界面字体是 Segoe UI Variable（Text 光学尺寸用于正文字号），Windows 10 没有就退回 Segoe UI。
        // 中文等字符由 DirectWrite 的系统字体回退自动处理（微软雅黑）。
        const family = if (dw.hasFamily(L("Segoe UI Variable Text"))) L("Segoe UI Variable Text") else L("Segoe UI");
        const icon_family: ?[*:0]const u16 = if (dw.hasFamily(L("Segoe Fluent Icons")))
            L("Segoe Fluent Icons")
        else if (dw.hasFamily(L("Segoe MDL2 Assets")))
            L("Segoe MDL2 Assets")
        else
            null;

        const text = try makeFormat(dw, family, 12, locale, dwrite.TEXT_ALIGNMENT_LEADING);
        errdefer text.release();
        const text_right = try makeFormat(dw, family, 12, locale, dwrite.TEXT_ALIGNMENT_TRAILING);
        errdefer text_right.release();
        const address = try makeFormat(dw, family, 12, locale, dwrite.TEXT_ALIGNMENT_LEADING);
        errdefer address.release();
        const hint = try makeFormat(dw, family, 14, locale, dwrite.TEXT_ALIGNMENT_CENTER);
        errdefer hint.release();
        const icon: ?*dwrite.TextFormat = if (icon_family) |fam| try makeFormat(dw, fam, 16, locale, dwrite.TEXT_ALIGNMENT_CENTER) else null;
        errdefer if (icon) |i| i.release();
        const icon_small: ?*dwrite.TextFormat = if (icon_family) |fam| try makeFormat(dw, fam, 8, locale, dwrite.TEXT_ALIGNMENT_CENTER) else null;
        errdefer if (icon_small) |i| i.release();

        // 长文件名 / 长路径在末尾显示“…”
        const ellipsis = try dw.createEllipsisTrimmingSign(text);
        errdefer ellipsis.release();
        const trim: dwrite.Trimming = .{ .granularity = dwrite.TRIMMING_GRANULARITY_CHARACTER };
        try text.setTrimming(trim, ellipsis);
        try address.setTrimming(trim, ellipsis);

        return .{
            .d2d = f,
            .dw = dw,
            .text = text,
            .text_right = text_right,
            .address = address,
            .hint = hint,
            .icon = icon,
            .icon_small = icon_small,
            .ellipsis = ellipsis,
        };
    }

    fn makeFormat(dw: *dwrite.Factory, family: [*:0]const u16, size: f32, locale: [*:0]const u16, align_: u32) !*dwrite.TextFormat {
        const f = try dw.createTextFormat(family, dwrite.FONT_WEIGHT_NORMAL, size, locale);
        errdefer f.release();
        try f.setTextAlignment(align_);
        try f.setParagraphAlignment(dwrite.PARAGRAPH_ALIGNMENT_CENTER);
        try f.setWordWrapping(dwrite.WORD_WRAPPING_NO_WRAP);
        return f;
    }

    fn deinit(g: *Gfx) void {
        g.discardTarget();
        g.ellipsis.release();
        if (g.icon_small) |i| i.release();
        if (g.icon) |i| i.release();
        g.hint.release();
        g.address.release();
        g.text_right.release();
        g.text.release();
        g.dw.release();
        g.d2d.release();
    }

    fn ensureTarget(g: *Gfx, hwnd: win32.HWND, dpi: f32) !*d2d.HwndRenderTarget {
        if (g.rt) |rt| return rt;
        var rc: win32.RECT = undefined;
        _ = win32.GetClientRect(hwnd, &rc);
        const rt = try g.d2d.createHwndRenderTarget(&.{ .dpiX = dpi, .dpiY = dpi }, &.{
            .hwnd = hwnd,
            .pixelSize = .{ .width = @intCast(rc.right - rc.left), .height = @intCast(rc.bottom - rc.top) },
            .presentOptions = d2d.PRESENT_OPTIONS_NONE,
        });
        errdefer rt.release();
        g.brush = try rt.createSolidColorBrush(.rgb(0));
        g.rt = rt;
        return rt;
    }

    fn discardTarget(g: *Gfx) void {
        if (g.brush) |b| b.release();
        if (g.rt) |rt| rt.release();
        g.brush = null;
        g.rt = null;
    }
};

// ======================================================================== 绘制

/// 一帧内的绘制上下文：一个画刷反复改颜色，比为每种颜色建一个画刷更省 GPU 资源。
const Painter = struct {
    rt: *d2d.HwndRenderTarget,
    brush: *d2d.SolidColorBrush,

    fn b(p: Painter) *d2d.Brush {
        return p.brush.asBrush();
    }
    fn fill(p: Painter, r: d2d.RectF, c: d2d.ColorF) void {
        p.brush.setColor(c);
        p.rt.fillRectangle(r, p.b());
    }
    fn fillRound(p: Painter, r: d2d.RectF, radius: f32, c: d2d.ColorF) void {
        p.brush.setColor(c);
        p.rt.fillRoundedRectangle(.{ .rect = r, .radiusX = radius, .radiusY = radius }, p.b());
    }
    fn strokeRound(p: Painter, r: d2d.RectF, radius: f32, c: d2d.ColorF, w: f32) void {
        p.brush.setColor(c);
        p.rt.drawRoundedRectangle(.{ .rect = r, .radiusX = radius, .radiusY = radius }, p.b(), w);
    }
    fn hline(p: Painter, x0: f32, x1: f32, y: f32, c: d2d.ColorF) void {
        p.brush.setColor(c);
        p.rt.drawLine(.{ .x = x0, .y = y }, .{ .x = x1, .y = y }, p.b(), 1);
    }
    fn vline(p: Painter, x: f32, y0: f32, y1: f32, c: d2d.ColorF) void {
        p.brush.setColor(c);
        p.rt.drawLine(.{ .x = x, .y = y0 }, .{ .x = x, .y = y1 }, p.b(), 1);
    }
    fn text(p: Painter, s: []const u16, f: *dwrite.TextFormat, r: d2d.RectF, c: d2d.ColorF) void {
        p.brush.setColor(c);
        p.rt.drawText(s, f, r, p.b(), d2d.DRAW_TEXT_OPTIONS_CLIP | d2d.DRAW_TEXT_OPTIONS_ENABLE_COLOR_FONT);
    }
};

fn paint(self: *App) void {
    const rt = self.gfx.ensureTarget(self.hwnd, self.dpi) catch return;
    const p: Painter = .{ .rt = rt, .brush = self.gfx.brush.? };
    const pal = self.pal;
    const animating = self.stepScrollAnimation();
    const hit = self.currentHit();

    rt.beginDraw();
    rt.setTextAntialiasMode(d2d.TEXT_ANTIALIAS_MODE_DEFAULT);
    rt.clear(pal.content);

    self.paintToolbar(p, hit);
    self.paintHeader(p, hit);
    self.paintRows(p, hit);
    self.paintScrollbar(p, hit);
    self.paintStatus(p);

    const hr = rt.endDraw();
    if (hr == d2d.ERR_RECREATE_TARGET) {
        self.gfx.discardTarget();
        self.invalidate();
    } else if (animating) {
        self.invalidate();
    }
}

fn paintToolbar(self: *App, p: Painter, hit: Hit) void {
    const pal = self.pal;
    p.fill(.{ .left = 0, .top = 0, .right = self.width, .bottom = toolbar_h }, pal.toolbar);

    // ---- 后退 / 前进 / 上一级 / 刷新
    inline for (comptime std.enums.values(Button)) |b| {
        const r = b.rect();
        const enabled = self.buttonEnabled(b);
        if (enabled) {
            if (self.pressed == b) {
                p.fillRound(r, corner, pal.press);
            } else if (hit == .button and hit.button == b) {
                p.fillRound(r, corner, pal.hover);
            }
        }
        const color = if (enabled) pal.text else pal.text3;
        if (self.gfx.icon) |f| {
            const g = [1]u16{b.glyph()};
            p.text(&g, f, r, color);
        } else {
            const fallback = switch (b) {
                .back => L("←"),
                .forward => L("→"),
                .up => L("↑"),
                .refresh => L("⟳"),
            };
            p.text(fallback, self.gfx.hint, r, color);
        }
    }

    // ---- 地址栏：圆角输入框样式，悬停时边框加深
    const a = self.addressRect();
    p.fillRound(a, corner, pal.field);
    p.strokeRound(insetRect(a, 0.5), corner, if (hit == .address) pal.text3 else pal.field_border, 1);
    const shown: []const u16 = if (self.path.items.len == 0) L("此电脑") else self.path.items;
    p.text(shown, self.gfx.address, .{ .left = a.left + 10, .top = a.top, .right = a.right - 10, .bottom = a.bottom }, pal.text);

    p.hline(0, self.width, toolbar_h - 0.5, pal.line);
}

fn paintHeader(self: *App, p: Painter, hit: Hit) void {
    const pal = self.pal;
    const top = toolbar_h;
    const bottom = top + header_h;
    const nr = self.nameRight();
    const cr = self.contentRight();
    const cols = [_]struct { c: Column, key: entries.SortKey, left: f32, right: f32, label: []const u16, right_align: bool }{
        .{ .c = .name, .key = .name, .left = 4, .right = nr, .label = L("名称"), .right_align = false },
        .{ .c = .modified, .key = .modified, .left = nr, .right = nr + col_date_w, .label = L("修改日期"), .right_align = false },
        .{ .c = .size, .key = .size, .left = nr + col_date_w, .right = cr, .label = L("大小"), .right_align = true },
    };
    for (cols, 0..) |col, i| {
        const cell: d2d.RectF = .{ .left = col.left, .top = top + 2, .right = col.right - 2, .bottom = bottom - 2 };
        if (hit == .header and hit.header == col.c) p.fillRound(cell, corner, pal.hover);
        const text_l = if (i == 0) pad + icon_slot else col.left + pad;
        const tr: d2d.RectF = .{ .left = text_l, .top = top, .right = col.right - pad, .bottom = bottom };
        p.text(col.label, if (col.right_align) self.gfx.text_right else self.gfx.text, tr, pal.text2);
        // 排序指示：和 Win11 资源管理器一样，小箭头在列标题顶部居中
        if (self.sort_key == col.key) {
            const chev: d2d.RectF = .{ .left = col.left, .top = top, .right = col.right, .bottom = top + 10 };
            if (self.gfx.icon_small) |f| {
                const g = [1]u16{if (self.sort_dir == .asc) glyph_chevron_up else glyph_chevron_down};
                p.text(&g, f, chev, pal.text2);
            } else {
                p.text(if (self.sort_dir == .asc) L("▲") else L("▼"), self.gfx.text, chev, pal.text3);
            }
        }
        // 列分隔线：短竖线，不贯穿整个标题
        if (i > 0) p.vline(col.left - 0.5, top + 8, bottom - 8, pal.line);
    }
    p.hline(0, self.width, bottom - 0.5, pal.line);
}

fn paintRows(self: *App, p: Painter, hit: Hit) void {
    const pal = self.pal;
    const top = listTop();
    const view_h = self.listHeight();
    const nr = self.nameRight();
    const cr = self.contentRight();
    const n = self.rowCount();

    p.rt.pushClip(.{ .left = 0, .top = top, .right = self.width, .bottom = top + view_h });
    defer p.rt.popClip();

    if (n == 0) {
        const msg: ?[]const u16 = switch (self.status) {
            .loading => L("正在读取…"),
            .failed => |e| errorText(e),
            .ok => L("此文件夹为空"),
            .idle => null,
        };
        if (msg) |m| p.text(m, self.gfx.hint, .{ .left = 0, .top = top, .right = self.width, .bottom = top + @min(view_h, 160) }, if (self.status == .failed) pal.err else pal.text2);
        return;
    }

    const first: u32 = @intFromFloat(@floor(self.scroll / row_h));
    const visible: u32 = @intFromFloat(@ceil(view_h / row_h) + 1);
    const last = @min(n, first +| visible);
    const s = self.list.items.slice();
    const attrs = s.items(.attrs);
    const sizes = s.items(.size);
    const mtimes = s.items(.mtime);
    const drives_view = self.path.items.len == 0;
    var tbuf: [40]u16 = undefined;

    var row = first;
    while (row < last) : (row += 1) {
        const idx = self.list.order.items[row];
        const y = top + @as(f32, @floatFromInt(row)) * row_h - self.scroll;
        const a = attrs[idx];
        const name = self.list.name(idx);
        const selected = self.sel == row;
        const hovered = hit == .row and hit.row == row;

        // ---- 背景：圆角高亮，选中时左侧一条强调色竖条（Win11 列表样式）；窗口失焦时变灰
        const bg: d2d.RectF = .{ .left = 4, .top = y + 1, .right = cr - 2, .bottom = y + row_h - 1 };
        if (selected) {
            const c = if (!self.focused) pal.sel_inactive else if (hovered) pal.sel_hover else pal.sel;
            p.fillRound(bg, corner, c);
            if (self.focused) {
                const my = y + row_h / 2;
                p.fillRound(.{ .left = 4, .top = my - 8, .right = 7, .bottom = my + 8 }, 1.5, pal.accent);
            }
        } else if (hovered) {
            p.fillRound(bg, corner, pal.hover);
        }

        // ---- 图标：矢量绘制，不调用 SHGetFileInfo / 系统图像列表（见 ARCHITECTURE.md）
        const ix = pad;
        const iy = y + row_h / 2;
        if (drives_view) {
            drawDriveIcon(p, pal, ix, iy);
        } else if (a.DIRECTORY) {
            drawFolderIcon(p, pal, ix, iy);
        } else {
            drawFileIcon(p, pal, ix, iy, theme.kindColor(core.filetype.classify(name)));
        }
        if (a.REPARSE_POINT and !drives_view) {
            // 链接 / 联接 / 云端占位符：左下角一个强调色小圆点
            p.brush.setColor(pal.content);
            p.rt.fillEllipse(.{ .point = .{ .x = ix + 3, .y = iy + 5 }, .radiusX = 3.5, .radiusY = 3.5 }, p.b());
            p.brush.setColor(pal.accent);
            p.rt.fillEllipse(.{ .point = .{ .x = ix + 3, .y = iy + 5 }, .radiusX = 2.5, .radiusY = 2.5 }, p.b());
        }

        // ---- 文字
        const text_color = if (a.HIDDEN) pal.text3 else pal.text;
        p.text(name, self.gfx.text, .{ .left = pad + icon_slot, .top = y, .right = nr - 8, .bottom = y + row_h }, text_color);
        if (mtimes[idx] != 0) {
            if (localDateTime(mtimes[idx])) |dt| {
                p.text(core.format.dateTime(&tbuf, dt), self.gfx.text, .{ .left = nr + pad, .top = y, .right = nr + col_date_w - 8, .bottom = y + row_h }, pal.text2);
            }
        }
        if (!a.DIRECTORY) {
            p.text(core.format.sizeColumn(&tbuf, sizes[idx]), self.gfx.text_right, .{ .left = nr + col_date_w, .top = y, .right = cr - pad, .bottom = y + row_h }, pal.text2);
        }
    }
}

fn paintScrollbar(self: *App, p: Painter, hit: Hit) void {
    const active = hit == .scrollbar or self.drag_grab != null;
    const t = self.thumbRect(active) orelse return;
    const pal = self.pal;
    if (active) {
        p.fillRound(.{ .left = t.left - 2, .top = listTop() + 1, .right = t.right + 2, .bottom = listTop() + self.listHeight() - 1 }, 4, pal.track);
    }
    p.fillRound(t, (t.right - t.left) / 2, if (active) pal.thumb_hover else pal.thumb);
}

fn paintStatus(self: *App, p: Painter) void {
    const pal = self.pal;
    const sy = self.height - status_h;
    p.fill(.{ .left = 0, .top = sy, .right = self.width, .bottom = self.height }, pal.content);
    p.hline(0, self.width, sy + 0.5, pal.line);
    var sbuf: [256]u16 = undefined;
    const st = self.statusText(&sbuf);
    p.text(st, self.gfx.text, .{ .left = pad, .top = sy, .right = self.width - pad, .bottom = self.height }, if (self.status == .failed) pal.err else pal.text2);
}

fn insetRect(r: d2d.RectF, d: f32) d2d.RectF {
    return .{ .left = r.left + d, .top = r.top + d, .right = r.right - d, .bottom = r.bottom - d };
}

/// 文件夹：后片 + 标签 + 前片两色，接近 Win11 的文件夹造型。16×14 DIP。
fn drawFolderIcon(p: Painter, pal: *const theme.Palette, x: f32, cy: f32) void {
    p.fillRound(.{ .left = x, .top = cy - 7, .right = x + 7, .bottom = cy - 3 }, 1.5, pal.folder_back);
    p.fillRound(.{ .left = x, .top = cy - 5, .right = x + 16, .bottom = cy + 6 }, 1.5, pal.folder_back);
    p.fillRound(.{ .left = x, .top = cy - 3, .right = x + 16, .bottom = cy + 6 }, 1.5, pal.folder);
}

/// 文件：带描边的纸张，底部按类型着色。12×15 DIP。
fn drawFileIcon(p: Painter, pal: *const theme.Palette, x: f32, cy: f32, band: ?d2d.ColorF) void {
    const r: d2d.RectF = .{ .left = x + 2.5, .top = cy - 7.5, .right = x + 13.5, .bottom = cy + 7.5 };
    p.fillRound(r, 1.5, pal.page);
    if (band) |c| p.fill(.{ .left = r.left + 0.5, .top = cy + 2, .right = r.right - 0.5, .bottom = r.bottom - 0.5 }, c);
    p.strokeRound(r, 1.5, pal.page_border, 1);
}

/// 驱动器：圆角机身 + 一条指示灯。
fn drawDriveIcon(p: Painter, pal: *const theme.Palette, x: f32, cy: f32) void {
    p.fillRound(.{ .left = x, .top = cy - 4, .right = x + 16, .bottom = cy + 5 }, 2, pal.drive);
    p.fillRound(.{ .left = x + 3, .top = cy + 0.5, .right = x + 8, .bottom = cy + 2 }, 0.75, pal.accent);
}

fn localDateTime(ft: i64) ?core.format.DateTime {
    const st = win32.fileTimeToLocal(ft) orelse return core.format.fileTimeToUtc(ft);
    return .{
        .year = st.wYear,
        .month = @intCast(st.wMonth),
        .day = @intCast(st.wDay),
        .hour = @intCast(st.wHour),
        .minute = @intCast(st.wMinute),
    };
}

fn errorText(e: dirscan.Error) []const u16 {
    return switch (e) {
        error.AccessDenied => L("拒绝访问"),
        error.FileNotFound => L("找不到该位置"),
        error.NotDir => L("不是文件夹"),
        error.BadPathName => L("路径无效"),
        error.NameTooLong => L("路径太长"),
        error.OutOfMemory => L("内存不足"),
        error.Corrupt => L("文件系统返回了无法解析的数据"),
        error.Canceled => L("已取消"),
        error.Unexpected => L("读取失败（未知错误）"),
    };
}

fn statusText(self: *const App, buf: *[256]u16) []const u16 {
    var tmp: [256]u8 = undefined;
    const s: []const u8 = switch (self.status) {
        .idle => std.fmt.bufPrint(&tmp, "{d} 个项目", .{self.list.len()}) catch "",
        .loading => "正在读取…",
        .ok => |ok| blk: {
            var size_buf: [40]u16 = undefined;
            const size_w = core.format.sizeHuman(&size_buf, self.list.total_file_bytes);
            var size_a: [40]u8 = undefined;
            for (size_w, 0..) |c, i| size_a[i] = @intCast(c);
            break :blk std.fmt.bufPrint(&tmp, "{d} 个项目（{d} 个文件夹，{d} 个文件，共 {s}）   读取用时 {d:.2} ms", .{
                self.list.len(),
                self.list.dir_count,
                self.list.file_count,
                size_a[0..size_w.len],
                @as(f64, @floatFromInt(ok.elapsed_ns)) / std.time.ns_per_ms,
            }) catch "";
        },
        .failed => |e| {
            const t = errorText(e);
            @memcpy(buf[0..t.len], t);
            return buf[0..t.len];
        },
    };
    const n = std.unicode.utf8ToUtf16Le(buf, s) catch 0;
    return buf[0..n];
}
