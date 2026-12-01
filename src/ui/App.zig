//! 主窗口：状态、输入、绘制。
//!
//! 设计要点：
//!   * 虚拟列表：只为屏幕上可见的几十行生成文本和绘制命令，100 万个条目和 100 个条目一样流畅。
//!   * UI 线程不做磁盘 I/O；扫描和首次排序都在后台线程（见 loader.zig）。
//!   * 不用 Shell 命名空间（IShellFolder / IShellItem / 属性系统 / 图标覆盖层 / 缩略图处理程序），
//!     这些才是系统资源管理器慢的主要原因。

const std = @import("std");
const core = @import("core");
const win32 = @import("../platform/win/win32.zig");
const d2d = @import("../platform/win/d2d.zig");
const dwrite = @import("../platform/win/dwrite.zig");
const com = @import("../platform/win/com.zig");
const dirscan = @import("../platform/win/dirscan.zig");
const loader_mod = @import("loader.zig");

const entries = core.entries;
const Allocator = std.mem.Allocator;
const L = std.unicode.utf8ToUtf16LeStringLiteral;

const App = @This();

// ---- 布局（DIP，1/96 英寸）
const top_h: f32 = 34;
const header_h: f32 = 26;
const row_h: f32 = 24;
const status_h: f32 = 24;
const pad: f32 = 10;
const icon_w: f32 = 22;
const col_date_w: f32 = 150;
const col_size_w: f32 = 110;
const scrollbar_w: f32 = 8;

// ---- 配色（编译期从十六进制换算）
const Theme = struct {
    const bg = d2d.ColorF.rgb(0xFFFFFF);
    const bar = d2d.ColorF.rgb(0xF3F3F3);
    const line = d2d.ColorF.rgb(0xE1E1E1);
    const text = d2d.ColorF.rgb(0x1B1B1B);
    const dim = d2d.ColorF.rgb(0x6B6B6B);
    const sel = d2d.ColorF.rgb(0xCCE8FF);
    const folder = d2d.ColorF.rgb(0xE8B33A);
    const file = d2d.ColorF.rgb(0x9AA3AD);
    const link = d2d.ColorF.rgb(0x3A8EE8);
    const err = d2d.ColorF.rgb(0xC42B1C);
    const thumb = d2d.ColorF.rgb(0xC2C2C2);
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
scroll: f32 = 0,
status: Status = .idle,

dpi: f32 = 96,
width: f32 = 0,
height: f32 = 0,

typeahead: [64]u16 = undefined,
typeahead_len: usize = 0,
typeahead_time: u32 = 0,

pub fn create(gpa: Allocator, start_path: []const u16) !*App {
    const self = try gpa.create(App);
    errdefer gpa.destroy(self);
    self.* = .{ .gpa = gpa };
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

    self.loader = .{ .gpa = gpa, .hwnd = self.hwnd };
    self.dpi = @floatFromInt(win32.GetDpiForWindow(self.hwnd));
    if (self.dpi == 0) self.dpi = 96;
    self.syncClientSize();
    try self.navigate(start_path, .no_history);
    _ = win32.ShowWindow(self.hwnd, win32.SW_SHOWDEFAULT);
    return self;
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
    self.scroll = 0;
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
    self.scroll = 0;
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

// ======================================================================== 选择 / 滚动

fn rowCount(self: *const App) u32 {
    return @intCast(self.list.order.items.len);
}

fn listTop() f32 {
    return top_h + header_h;
}

fn listHeight(self: *const App) f32 {
    return @max(0, self.height - listTop() - status_h);
}

fn maxScroll(self: *const App) f32 {
    return @max(0, @as(f32, @floatFromInt(self.rowCount())) * row_h - self.listHeight());
}

fn clampScroll(self: *App) void {
    self.scroll = std.math.clamp(self.scroll, 0, self.maxScroll());
}

fn ensureVisible(self: *App) void {
    const row = self.sel orelse return self.clampScroll();
    const y = @as(f32, @floatFromInt(row)) * row_h;
    if (y < self.scroll) self.scroll = y;
    if (y + row_h > self.scroll + self.listHeight()) self.scroll = y + row_h - self.listHeight();
    self.clampScroll();
}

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

// ======================================================================== 输入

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

const Column = enum { name, modified, size };

fn columnAt(self: *const App, x: f32) Column {
    const right = self.width - scrollbar_w;
    if (x >= right - col_size_w) return .size;
    if (x >= right - col_size_w - col_date_w) return .modified;
    return .name;
}

fn rowAt(self: *const App, y: f32) ?u32 {
    if (y < listTop() or y >= listTop() + self.listHeight()) return null;
    const row: u32 = @intFromFloat((y - listTop() + self.scroll) / row_h);
    return if (row < self.rowCount()) row else null;
}

fn onMouseDown(self: *App, x: f32, y: f32) void {
    if (y >= top_h and y < listTop()) {
        self.setSort(switch (self.columnAt(x)) {
            .name => .name,
            .modified => .modified,
            .size => .size,
        });
        return;
    }
    if (self.rowAt(y)) |row| {
        self.sel = row;
        self.invalidate();
    }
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
        win32.WM_MOUSEWHEEL => {
            const delta: i16 = @bitCast(win32.hiword(@as(isize, @bitCast(wp))));
            var lines: u32 = 3;
            _ = win32.SystemParametersInfoW(win32.SPI_GETWHEELSCROLLLINES, 0, &lines, 0);
            self.scroll -= @as(f32, @floatFromInt(delta)) / win32.WHEEL_DELTA * @as(f32, @floatFromInt(lines)) * row_h;
            self.clampScroll();
            self.invalidate();
            return 0;
        },
        win32.WM_LBUTTONDOWN => {
            self.onMouseDown(self.toDip(win32.xParam(lp)), self.toDip(win32.yParam(lp)));
            return 0;
        },
        win32.WM_LBUTTONDBLCLK => {
            if (self.rowAt(self.toDip(win32.yParam(lp)))) |row| {
                self.sel = row;
                self.openSelected() catch |e| self.report(e);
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

// ======================================================================== 绘制

const Gfx = struct {
    d2d: *d2d.Factory,
    dw: *dwrite.Factory,
    text: *dwrite.TextFormat,
    text_right: *dwrite.TextFormat,
    header: *dwrite.TextFormat,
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

        const family = L("Segoe UI"); // 中文等字符由 DirectWrite 系统字体回退自动处理
        const text = try makeFormat(dw, family, dwrite.FONT_WEIGHT_NORMAL, locale, dwrite.TEXT_ALIGNMENT_LEADING);
        errdefer text.release();
        const text_right = try makeFormat(dw, family, dwrite.FONT_WEIGHT_NORMAL, locale, dwrite.TEXT_ALIGNMENT_TRAILING);
        errdefer text_right.release();
        const header = try makeFormat(dw, family, dwrite.FONT_WEIGHT_SEMI_BOLD, locale, dwrite.TEXT_ALIGNMENT_LEADING);
        errdefer header.release();
        // 长文件名在末尾显示“…”
        const ellipsis = try dw.createEllipsisTrimmingSign(text);
        try text.setTrimming(.{ .granularity = dwrite.TRIMMING_GRANULARITY_CHARACTER }, ellipsis);

        return .{ .d2d = f, .dw = dw, .text = text, .text_right = text_right, .header = header, .ellipsis = ellipsis };
    }

    fn makeFormat(dw: *dwrite.Factory, family: [*:0]const u16, weight: u32, locale: [*:0]const u16, align_: u32) !*dwrite.TextFormat {
        const f = try dw.createTextFormat(family, weight, 12.0, locale);
        errdefer f.release();
        try f.setTextAlignment(align_);
        try f.setParagraphAlignment(dwrite.PARAGRAPH_ALIGNMENT_CENTER);
        try f.setWordWrapping(dwrite.WORD_WRAPPING_NO_WRAP);
        return f;
    }

    fn deinit(g: *Gfx) void {
        g.discardTarget();
        g.ellipsis.release();
        g.header.release();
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
        g.brush = try rt.createSolidColorBrush(Theme.text);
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

fn paint(self: *App) void {
    const rt = self.gfx.ensureTarget(self.hwnd, self.dpi) catch return;
    const brush = self.gfx.brush.?;
    const b = brush.asBrush();

    rt.beginDraw();
    rt.clear(Theme.bg);

    const w = self.width;
    const right = w - scrollbar_w;

    // ---- 地址栏
    brush.setColor(Theme.bar);
    rt.fillRectangle(.{ .left = 0, .top = 0, .right = w, .bottom = top_h }, b);
    brush.setColor(Theme.text);
    const shown_path: []const u16 = if (self.path.items.len == 0) L("此电脑") else self.path.items;
    rt.drawText(shown_path, self.gfx.text, .{ .left = pad, .top = 0, .right = w - pad, .bottom = top_h }, b, d2d.DRAW_TEXT_OPTIONS_CLIP);

    // ---- 列标题
    const hy = top_h;
    brush.setColor(Theme.line);
    rt.drawLine(.{ .x = 0, .y = hy + header_h - 0.5 }, .{ .x = w, .y = hy + header_h - 0.5 }, b, 1);
    brush.setColor(Theme.dim);
    const name_r = right - col_size_w - col_date_w;
    self.drawHeader(rt, b, L("名称"), .name, pad + icon_w, name_r);
    self.drawHeader(rt, b, L("修改日期"), .modified, name_r + pad, name_r + col_date_w);
    self.drawHeader(rt, b, L("大小"), .size, name_r + col_date_w + pad, right - pad);

    // ---- 行（只画可见部分）
    const top = listTop();
    const view_h = self.listHeight();
    rt.pushClip(.{ .left = 0, .top = top, .right = w, .bottom = top + view_h });
    const n = self.rowCount();
    const first: u32 = @intFromFloat(@floor(self.scroll / row_h));
    const visible: u32 = @intFromFloat(@ceil(view_h / row_h) + 1);
    const last = @min(n, first +| visible);
    const s = self.list.items.slice();
    const attrs = s.items(.attrs);
    const sizes = s.items(.size);
    const mtimes = s.items(.mtime);
    var tbuf: [40]u16 = undefined;

    var row = first;
    while (row < last) : (row += 1) {
        const idx = self.list.order.items[row];
        const y = top + @as(f32, @floatFromInt(row)) * row_h - self.scroll;
        const a = attrs[idx];
        if (self.sel == row) {
            brush.setColor(Theme.sel);
            rt.fillRectangle(.{ .left = 0, .top = y, .right = right, .bottom = y + row_h }, b);
        }
        // 图标：不调用 SHGetFileInfo / 系统图像列表（这是资源管理器卡顿的大头），用简单图形区分类型
        brush.setColor(if (a.REPARSE_POINT) Theme.link else if (a.DIRECTORY) Theme.folder else Theme.file);
        const iy = y + row_h / 2;
        if (a.DIRECTORY) {
            rt.fillRectangle(.{ .left = pad, .top = iy - 5, .right = pad + 15, .bottom = iy + 6 }, b);
            rt.fillRectangle(.{ .left = pad, .top = iy - 7, .right = pad + 7, .bottom = iy - 4 }, b);
        } else {
            rt.drawRectangle(.{ .left = pad + 2.5, .top = iy - 7.5, .right = pad + 12.5, .bottom = iy + 6.5 }, b, 1);
        }

        brush.setColor(if (a.HIDDEN) Theme.dim else Theme.text);
        rt.drawText(self.list.name(idx), self.gfx.text, .{ .left = pad + icon_w, .top = y, .right = name_r - 4, .bottom = y + row_h }, b, d2d.DRAW_TEXT_OPTIONS_CLIP | d2d.DRAW_TEXT_OPTIONS_ENABLE_COLOR_FONT);

        brush.setColor(Theme.dim);
        if (mtimes[idx] != 0) {
            if (localDateTime(mtimes[idx])) |dt| {
                rt.drawText(core.format.dateTime(&tbuf, dt), self.gfx.text, .{ .left = name_r + pad, .top = y, .right = name_r + col_date_w, .bottom = y + row_h }, b, d2d.DRAW_TEXT_OPTIONS_CLIP);
            }
        }
        if (!a.DIRECTORY) {
            rt.drawText(core.format.sizeColumn(&tbuf, sizes[idx]), self.gfx.text_right, .{ .left = name_r + col_date_w, .top = y, .right = right - pad, .bottom = y + row_h }, b, d2d.DRAW_TEXT_OPTIONS_CLIP);
        }
    }
    rt.popClip();

    // ---- 滚动条
    const content_h = @as(f32, @floatFromInt(n)) * row_h;
    if (content_h > view_h and view_h > 0) {
        const thumb_h = @max(24, view_h * view_h / content_h);
        const thumb_y = top + (view_h - thumb_h) * (self.scroll / self.maxScroll());
        brush.setColor(Theme.thumb);
        rt.fillRectangle(.{ .left = w - scrollbar_w + 2, .top = thumb_y, .right = w - 2, .bottom = thumb_y + thumb_h }, b);
    }

    // ---- 状态栏
    const sy = self.height - status_h;
    brush.setColor(Theme.bar);
    rt.fillRectangle(.{ .left = 0, .top = sy, .right = w, .bottom = self.height }, b);
    var sbuf: [256]u16 = undefined;
    const st = self.statusText(&sbuf);
    brush.setColor(if (self.status == .failed) Theme.err else Theme.dim);
    rt.drawText(st, self.gfx.text, .{ .left = pad, .top = sy, .right = w - pad, .bottom = self.height }, b, d2d.DRAW_TEXT_OPTIONS_CLIP);

    const hr = rt.endDraw();
    if (hr == d2d.ERR_RECREATE_TARGET) {
        self.gfx.discardTarget();
        self.invalidate();
    }
}

fn drawHeader(self: *App, rt: *d2d.HwndRenderTarget, b: *d2d.Brush, label: []const u16, key: entries.SortKey, left: f32, right: f32) void {
    var buf: [32]u16 = undefined;
    @memcpy(buf[0..label.len], label);
    var n = label.len;
    if (self.sort_key == key) {
        buf[n] = ' ';
        buf[n + 1] = if (self.sort_dir == .asc) 0x2191 else 0x2193; // ↑ ↓
        n += 2;
    }
    rt.drawText(buf[0..n], self.gfx.header, .{ .left = left, .top = top_h, .right = right, .bottom = top_h + header_h }, b, d2d.DRAW_TEXT_OPTIONS_CLIP);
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
        .failed => |e| switch (e) {
            error.AccessDenied => "拒绝访问",
            error.FileNotFound => "找不到该位置",
            error.NotDir => "不是文件夹",
            error.BadPathName => "路径无效",
            error.NameTooLong => "路径太长",
            error.OutOfMemory => "内存不足",
            error.Corrupt => "文件系统返回了无法解析的数据",
            error.Canceled => "已取消",
            error.Unexpected => "读取失败（未知错误）",
        },
    };
    const n = std.unicode.utf8ToUtf16Le(buf, s) catch 0;
    return buf[0..n];
}
