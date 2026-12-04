//! 搜索框（工具栏右侧，和资源管理器一样）：在当前文件夹里递归搜索文件名，边搜边显示。
//!
//!   Ctrl+F / Ctrl+E / F3 或点击搜索框开始输入；停顿 150 ms 自动开始搜（回车立即搜）；
//!   Esc 清除搜索回到文件夹；换文件夹、换标签页时自动结束搜索。
//!
//! 搜索本身在 platform/win/search.zig：有卷索引（管理员、本地 NTFS）时在内存里搜，否则多线程 NT 枚举。结果是相对搜索根的路径，
//! 直接放进列表（entries.List 会把最后一段当作名字排序和显示），所以打开、复制、删除、
//! 右键菜单都不用改——它们一律用“当前文件夹 + 名字”拼路径。

const std = @import("std");
const core = @import("core");
const i18n = core.i18n;
const win32 = @import("../platform/win/win32.zig");
const d2d = @import("../platform/win/d2d.zig");
const search = @import("../platform/win/search.zig");
const App = @import("App.zig");
const binview = @import("binview.zig");
const searchsuggest = @import("searchsuggest.zig");

const L = std.unicode.utf8ToUtf16LeStringLiteral;

pub const WM_SEARCH = win32.WM_APP + 7; // 有新结果（wParam = 代号）
pub const WM_SEARCH_DONE = win32.WM_APP + 8; // 搜完（lParam = *Job）
pub const timer_debounce: usize = 3;
pub const timer_progress: usize = 4;
const debounce_ms = 150;

pub const State = struct {
    /// 当前生效的查询（空 = 没在搜索）
    query: std.ArrayList(u16) = .empty,
    /// 列表里显示的是搜索结果
    active: bool = false,
    running: bool = false,
    gen: std.atomic.Value(u32) = .init(0),
    /// 当前这次搜索（旧的搜索被取消后由它自己的完成消息释放）
    job: ?*Job = null,
    t0: i64 = 0,
    elapsed_ns: u64 = 0,
    dirs: u64 = 0,
    denied: u64 = 0,
    indexed: bool = false,
    /// 在此电脑 / 主页里搜：搜所有本地硬盘和 U 盘，结果是完整路径（App.fullNames）
    global: bool = false,

    pub fn deinit(s: *State, gpa: std.mem.Allocator) void {
        _ = s.gen.fetchAdd(1, .monotonic); // 让还在跑的搜索尽快停下；Job 由它自己的线程释放
        s.query.deinit(gpa);
    }
};

const Job = struct {
    gpa: std.mem.Allocator,
    gen: u32,
    current: *const std.atomic.Value(u32),
    root_nt: []u16,
    matcher: core.search.Matcher,
    sink: search.Sink,
    global: bool = false,

    fn destroy(j: *Job) void {
        var b = j.sink.take();
        b.deinit(j.gpa);
        j.matcher.deinit(j.gpa);
        j.gpa.free(j.root_nt);
        j.gpa.destroy(j);
    }

    fn run(j: *Job) void {
        const cancel: search.Cancel = .{ .current = j.current, .mine = j.gen };
        if (j.global) {
            // 每个本地硬盘、U 盘依次搜：有卷索引的在内存里搜（管理员、NTFS），没有的逐个文件夹枚举
            const mask = win32.GetLogicalDrives();
            for (0..26) |k| {
                if (mask >> @intCast(k) & 1 == 0) continue;
                if (cancel.current.load(.monotonic) != cancel.mine) break;
                const letter: u16 = @intCast('A' + k);
                const root = [_:0]u16{ letter, ':', '\\' };
                const t = win32.GetDriveTypeW(&root);
                if (t != win32.DRIVE_FIXED and t != win32.DRIVE_REMOVABLE) continue;
                const nt_root = [_]u16{ '\\', '?', '?', '\\', letter, ':', '\\' };
                j.sink.prefix = .{ letter, ':', '\\' };
                j.sink.prefix_len = 3;
                if (!search.runIndexed(j.gpa, &nt_root, &j.matcher, &j.sink, cancel))
                    search.run(j.gpa, &nt_root, &j.matcher, &j.sink, cancel, 0) catch {};
            }
        } else if (!search.runIndexed(j.gpa, j.root_nt, &j.matcher, &j.sink, cancel))
            search.run(j.gpa, j.root_nt, &j.matcher, &j.sink, cancel, 0) catch {};
        // UI 收到后释放；窗口已经没了就自己释放
        if (!win32.PostMessageW(j.sink.hwnd.?, WM_SEARCH_DONE, j.gen, @bitCast(@intFromPtr(j))).toBool()) j.destroy();
    }
};

// ---------------------------------------------------------------- 几何

fn rect(self: *const App) d2d.RectF {
    return self.searchRect();
}

fn clearRect(r: d2d.RectF) d2d.RectF {
    const c = (r.top + r.bottom) / 2;
    return .{ .left = r.right - 30, .top = c - 12, .right = r.right - 4, .bottom = c + 12 };
}

fn editRect(r: d2d.RectF) d2d.RectF {
    return .{ .left = r.left + 30, .top = r.top + 7, .right = r.right - 32, .bottom = r.bottom - 6 };
}

pub fn hitTest(self: *const App, x: f32, y: f32) ?App.Hit {
    const r = rect(self);
    if (x < r.left or x >= r.right or y < r.top or y >= r.bottom) return null;
    const c = clearRect(r);
    if (self.search.query.items.len > 0 and x >= c.left) return .search_clear;
    return .search_box;
}

// ---------------------------------------------------------------- 输入

/// 进入搜索框输入（Ctrl+F / Ctrl+E / F3 / 点击）。
pub fn beginEdit(self: *App) void {
    if (binview.active(self) or @import("netview.zig").active(self)) return self.setNotice("请先打开一个文件夹再搜索", .{}, false);
    if (@import("zipview.zig").active(self)) return self.setNotice("压缩包里暂不支持搜索，请先解压", .{}, false);
    if (self.edit) |e| {
        if (self.edit_kind == .search) {
            _ = win32.SetFocus(e);
            return;
        }
        self.endRename(true);
    }
    const edit = self.createEdit(self.search.query.items, editRect(rect(self)), 1024, false) orelse return;
    self.edit_kind = .search;
    _ = win32.SendMessageW(edit, win32.EM_SETSEL, 0, -1);
    searchsuggest.refresh(self, self.search.query.items);
    self.invalidate();
}

/// 编辑框内容变了（EN_CHANGE）：稍等一下再搜，连续输入时不会每个字都启动一次。
pub fn onChange(self: *App) void {
    _ = win32.SetTimer(self.hwnd, timer_debounce, debounce_ms, null);
    if (self.edit) |e| {
        var buf: [1025]u16 = undefined;
        const n: usize = @intCast(@max(0, win32.GetWindowTextW(e, &buf, buf.len)));
        searchsuggest.refresh(self, buf[0..n]);
    }
}

/// 防抖定时器到点：用编辑框里现在的文字搜索。
pub fn onDebounce(self: *App) void {
    _ = win32.KillTimer(self.hwnd, timer_debounce);
    const edit = self.edit orelse return;
    if (self.edit_kind != .search) return;
    var buf: [1025]u16 = undefined;
    const n: usize = @intCast(@max(0, win32.GetWindowTextW(edit, &buf, buf.len)));
    apply(self, buf[0..n]);
}

/// 编辑框结束（回车 / Esc / 点到别处）。
pub fn onEditEnd(self: *App, text: []const u16, cancel: bool) void {
    _ = win32.KillTimer(self.hwnd, timer_debounce);
    searchsuggest.close(self);
    if (cancel) return clear(self);
    if (trimmed(text).len > 0) searchsuggest.record(self, trimmed(text));
    apply(self, text);
}

pub fn onMouseDown(self: *App, hit: App.Hit) void {
    switch (hit) {
        .search_box => beginEdit(self),
        .search_clear => {
            if (self.edit != null and self.edit_kind == .search) {
                _ = win32.SetWindowTextW(self.edit.?, L(""));
                _ = win32.SetFocus(self.edit.?);
            }
            clear(self);
        },
        else => {},
    }
}

// ---------------------------------------------------------------- 搜索的开始和结束

fn trimmed(text: []const u16) []const u16 {
    return std.mem.trim(u16, text, L(" \t"));
}

/// 用 `text` 搜索（和当前查询相同就什么都不做）。空文字 = 结束搜索。
pub fn apply(self: *App, text: []const u16) void {
    const q = trimmed(text);
    if (q.len == 0) return clear(self);
    if (self.search.active and std.mem.eql(u16, q, self.search.query.items)) return;
    self.search.query.clearRetainingCapacity();
    self.search.query.appendSlice(self.gpa, q) catch return;
    start(self);
}

/// 用当前查询重新搜（刷新、删除、重命名之后）。
pub fn rerun(self: *App) void {
    if (self.search.query.items.len == 0) return;
    start(self);
}

fn start(self: *App) void {
    const s = &self.search;
    const gen = s.gen.fetchAdd(1, .monotonic) + 1;
    s.job = null;
    const first = !s.active;
    s.active = true;
    s.running = true;
    s.dirs = 0;
    s.denied = 0;
    s.indexed = false;
    s.global = everywhere(self);
    s.elapsed_ns = 0;
    s.t0 = qpc();
    if (first) self.stopWatcher(); // 结果来自很多文件夹，不监视当前文件夹（结束搜索时 navigate 会重新监视）
    self.loader.invalidate();

    // 清空列表，结果陆续进来
    self.list.deinit(self.gpa);
    self.list = .{};
    self.selected.unsetAll();
    self.selected.resize(self.gpa, 0, false) catch {};
    self.focus = null;
    self.anchor = null;
    self.jumpTo(0);
    self.status = .loading;
    self.invalidate();

    const job = self.gpa.create(Job) catch return fail(self);
    const root_nt = if (s.global) (self.gpa.alloc(u16, 0) catch {
        self.gpa.destroy(job);
        return fail(self);
    }) else blk: {
        const buf = self.gpa.alloc(u16, core.path.max_len + 8) catch {
            self.gpa.destroy(job);
            return fail(self);
        };
        const p = core.path.toNt(buf, self.path.items) catch {
            self.gpa.free(buf);
            self.gpa.destroy(job);
            return fail(self);
        };
        break :blk self.gpa.realloc(buf, p.len) catch buf[0..p.len];
    };
    const ck = win32.searchClock();
    const matcher = (core.search.Matcher.initWith(self.gpa, self.search.query.items, .{ .now = ck.now, .bias = ck.bias }) catch null) orelse {
        self.gpa.free(root_nt);
        self.gpa.destroy(job);
        return fail(self);
    };
    job.* = .{
        .gpa = self.gpa,
        .gen = gen,
        .current = &s.gen,
        .root_nt = root_nt,
        .matcher = matcher,
        .sink = .{ .hwnd = self.hwnd, .msg = WM_SEARCH, .gen = gen },
        .global = s.global,
    };
    const t = std.Thread.spawn(.{ .stack_size = 2 * 1024 * 1024 }, Job.run, .{job}) catch {
        job.destroy();
        return fail(self);
    };
    t.detach();
    s.job = job;
    _ = win32.SetTimer(self.hwnd, timer_progress, 100, null);
}

/// 这里搜索就是全盘搜：此电脑、主页、最近使用的文件（和资源管理器在这些地方的搜索范围一样，不限于一个文件夹）。
pub fn everywhere(self: *const App) bool {
    return self.path.items.len == 0 or @import("recentview.zig").active(self);
}

fn fail(self: *App) void {
    self.search.running = false;
    self.status = .idle;
    self.setNotice("无法开始搜索", .{}, true);
}

/// 结束搜索并回到文件夹（Esc、清除按钮、删光搜索框）。
pub fn clear(self: *App) void {
    if (!self.search.active) {
        self.search.query.clearRetainingCapacity();
        return;
    }
    reset(self);
    self.refresh() catch |e| self.report(e);
}

/// 不重新加载，只把搜索状态清掉（换文件夹 / 换标签页时，接下来本来就要加载新内容）。
pub fn reset(self: *App) void {
    const s = &self.search;
    _ = s.gen.fetchAdd(1, .monotonic);
    s.job = null;
    s.active = false;
    s.running = false;
    s.global = false;
    s.query.clearRetainingCapacity();
    _ = win32.KillTimer(self.hwnd, timer_debounce);
    _ = win32.KillTimer(self.hwnd, timer_progress);
    if (self.edit != null and self.edit_kind == .search) {
        // 编辑框还开着：清空文字但不触发新的搜索
        const e = self.edit.?;
        self.edit = null;
        _ = win32.DestroyWindow(e);
        _ = win32.SetFocus(self.hwnd);
    }
}

/// WM_SEARCH：把新结果接到列表末尾（按发现顺序；搜完再排序）。
pub fn onResults(self: *App, gen: usize) void {
    const job = self.search.job orelse return;
    if (job.gen != gen) return;
    take(self, job);
    self.invalidate();
}

fn take(self: *App, job: *Job) void {
    var batch = job.sink.take();
    defer batch.deinit(self.gpa);
    self.search.dirs = job.sink.dirs.load(.monotonic);
    self.search.denied = job.sink.denied.load(.monotonic);
    self.search.indexed = job.sink.indexed.load(.monotonic);
    if (batch.len() == 0) return;
    const s = batch.items.slice();
    const before = self.list.len();
    for (0..batch.len()) |i| {
        self.list.append(self.gpa, batch.name(@intCast(i)), .{
            .attrs = s.items(.attrs)[i],
            .size = s.items(.size)[i],
            .mtime = s.items(.mtime)[i],
            .ctime = s.items(.ctime)[i],
            .atime = s.items(.atime)[i],
            .reparse_tag = s.items(.reparse_tag)[i],
        }) catch break;
    }
    const after = self.list.len();
    self.list.appendRows(self.gpa, before) catch return;
    self.selected.resize(self.gpa, after, false) catch {};
    if (self.focus == null and self.list.rows() > 0) {
        self.focus = 0;
        self.anchor = 0;
    }
}

/// WM_SEARCH_DONE：收尾、排序、释放。
pub fn onDone(self: *App, job: *Job) void {
    defer job.destroy();
    if (self.search.job != job) return;
    take(self, job);
    self.search.job = null;
    self.search.running = false;
    self.search.elapsed_ns = @intFromFloat(@max(0, msSince(self.search.t0)) * std.time.ns_per_ms);
    _ = win32.KillTimer(self.hwnd, timer_progress);
    // 选中按条目下标记录，排序不影响；焦点是显示行，换算一下
    const focus_idx: ?u32 = if (self.focus) |row| self.list.order.items[row] else null;
    self.sortList() catch {};
    if (focus_idx) |want| self.focus = @intCast(std.mem.indexOfScalar(u32, self.list.order.items, want) orelse 0);
    self.anchor = self.focus;
    self.status = .idle;
    self.invalidate();
}

// ---------------------------------------------------------------- 绘制和状态栏

pub fn paint(self: *App, p: App.Painter, hit: App.Hit) void {
    const pal = self.pal;
    const r = rect(self);
    const editing = self.edit != null and self.edit_kind == .search;
    const hovered = hit == .search_box or hit == .search_clear;
    p.fillRound(r, App.corner, pal.field);
    p.strokeRound(App.insetRect(r, 0.5), App.corner, if (editing) pal.accent else if (hovered) pal.text3 else pal.field_border, 1);
    const g: d2d.RectF = .{ .left = r.left + 6, .top = r.top, .right = r.left + 28, .bottom = r.bottom };
    if (self.gfx.chevron) |f| {
        p.text(&[1]u16{0xE721}, f, g, pal.text2); // Search
    } else {
        p.text(L("⌕"), self.gfx.hint, g, pal.text2);
    }
    const q = self.search.query.items;
    if (q.len > 0) {
        const c = clearRect(r);
        if (hit == .search_clear) p.fillRound(c, App.corner, pal.hover);
        if (self.gfx.chevron) |f| p.text(&[1]u16{0xE711}, f, c, pal.text2) else p.text(L("×"), self.gfx.hint, c, pal.text2);
    }
    if (editing) return; // 系统编辑框盖在上面
    const tr: d2d.RectF = .{ .left = r.left + 30, .top = r.top, .right = r.right - 32, .bottom = r.bottom };
    if (q.len > 0) {
        p.text(q, self.gfx.address, tr, pal.text);
    } else {
        var buf: [300]u16 = undefined;
        p.text(placeholder(self, &buf), self.gfx.address, tr, pal.text3);
    }
}

fn placeholder(self: *const App, buf: *[300]u16) []const u16 {
    const pre = i18n.T("搜索“");
    const post = i18n.T("”");
    var it = core.path.crumbs(self.path.items);
    var last: []const u16 = &.{};
    while (it.next()) |c| last = self.path.items[c.label_start..c.label_end];
    if (last.len == 0 or last.len > 200) return i18n.T("搜索");
    var n: usize = 0;
    for ([_][]const u16{ pre, last, post }) |part| {
        @memcpy(buf[n..][0..part.len], part);
        n += part.len;
    }
    return buf[0..n];
}

/// 搜索时状态栏左边的那一段。
pub fn statusText(self: *const App, w: *std.Io.Writer) void {
    const s = &self.search;
    if (s.indexed) {
        if (s.running) {
            i18n.print(w, "正在搜索… 已找到 {d} 个项目（索引）", .{self.list.rows()}) catch {};
        } else {
            i18n.print(w, "找到 {d} 个项目（索引，用时 {d:.0} ms）", .{ self.list.rows(), @as(f64, @floatFromInt(s.elapsed_ns)) / std.time.ns_per_ms }) catch {};
        }
        return;
    }
    if (s.running) {
        i18n.print(w, "正在搜索… 已找到 {d} 个项目（已查看 {d} 个文件夹）", .{ self.list.rows(), s.dirs }) catch {};
    } else {
        i18n.print(w, "找到 {d} 个项目（查看了 {d} 个文件夹，用时 {d:.0} ms）", .{ self.list.rows(), s.dirs, @as(f64, @floatFromInt(s.elapsed_ns)) / std.time.ns_per_ms }) catch {};
    }
    if (s.denied > 0) i18n.print(w, "   {d} 个文件夹无权访问", .{s.denied}) catch {};
}

fn qpc() i64 {
    var v: i64 = 0;
    _ = std.os.windows.ntdll.RtlQueryPerformanceCounter(&v);
    return v;
}

fn msSince(t0: i64) f64 {
    var freq: i64 = 1;
    _ = std.os.windows.ntdll.RtlQueryPerformanceFrequency(&freq);
    return @as(f64, @floatFromInt(qpc() - t0)) * 1000.0 / @as(f64, @floatFromInt(freq));
}
