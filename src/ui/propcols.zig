//! Shell 属性列（尺寸、时长、作者、标题、标记）的取值：后台线程读，界面只查缓存。
//!
//! 画到某一行、缓存里没有（或者文件改过、要的列变多了），就把完整路径排进队列；
//! 后台线程后进先出地取（滚动时先读刚露出来的行），读完放进结果列表，
//! 通知一次窗口（WM_PROPS，界面没处理之前不重复发）。界面把结果并进缓存后重画。
//! 缓存按完整路径存，带修改时间和大小，文件变了就重读。换文件夹时缓存太大就清掉。

const std = @import("std");
const core = @import("core");
const win32 = @import("../platform/win/win32.zig");
const mediaprops = @import("../platform/win/mediaprops.zig");
const App = @import("App.zig");
const columns = @import("columns.zig");

pub const WM_PROPS = win32.WM_APP + 16;

const Want = mediaprops.Want;

const Entry = struct {
    mtime: i64,
    size: u64,
    want: Want,
    done: bool = false,
    props: mediaprops.Props = .{},
};

const Req = struct {
    path: [:0]u16,
    name_off: usize,
    want: Want,
};

const Res = struct {
    path: [:0]u16,
    want: Want,
    props: mediaprops.Props,
};

const PathCtx = struct {
    pub fn hash(_: PathCtx, k: []const u16) u64 {
        return std.hash.Wyhash.hash(0, std.mem.sliceAsBytes(k));
    }
    pub fn eql(_: PathCtx, a: []const u16, b: []const u16) bool {
        return std.mem.eql(u16, a, b);
    }
};

pub const State = struct {
    /// 只在界面线程用；键是完整路径（拥有内存）
    map: std.HashMapUnmanaged([]const u16, Entry, PathCtx, 80) = .empty,
    // ---- 下面这些两个线程共用，lock 保护
    lock: win32.SRWLOCK = .{},
    cond: win32.CONDITION_VARIABLE = .{},
    queue: std.ArrayList(Req) = .empty,
    results: std.ArrayList(Res) = .empty,
    posted: bool = false,
    stop: bool = false,
    thread: ?std.Thread = null,

    pub fn deinit(s: *State, gpa: std.mem.Allocator) void {
        if (s.thread) |t| {
            win32.AcquireSRWLockExclusive(&s.lock);
            s.stop = true;
            win32.WakeAllConditionVariable(&s.cond);
            win32.ReleaseSRWLockExclusive(&s.lock);
            t.join();
        }
        for (s.queue.items) |r| gpa.free(r.path);
        s.queue.deinit(gpa);
        for (s.results.items) |*r| {
            gpa.free(r.path);
            r.props.deinit(gpa);
        }
        s.results.deinit(gpa);
        clearMap(s, gpa);
        s.map.deinit(gpa);
    }
};

fn clearMap(s: *State, gpa: std.mem.Allocator) void {
    var it = s.map.iterator();
    while (it.next()) |e| {
        gpa.free(e.key_ptr.*);
        e.value_ptr.props.deinit(gpa);
    }
    s.map.clearRetainingCapacity();
}

pub fn isProp(k: columns.Kind) bool {
    return switch (k) {
        .dimensions, .duration, .authors, .title, .tags => true,
        else => false,
    };
}

fn wantOf(k: columns.Kind) Want {
    return switch (k) {
        .dimensions => .{ .size = true },
        .duration => .{ .duration = true },
        .authors => .{ .authors = true },
        .title => .{ .title = true },
        .tags => .{ .tags = true },
        else => .{},
    };
}

/// 现在打开的属性列一共要哪些。
fn wanted(self: *const App) Want {
    var w: Want = .{};
    for (self.columns.slice()) |c| w = @bitCast(@as(u8, @bitCast(w)) | @as(u8, @bitCast(wantOf(c.kind))));
    return w;
}

fn covers(have: Want, need: Want) bool {
    const h: u8 = @bitCast(have);
    const n: u8 = @bitCast(need);
    return h & n == n;
}

/// 换文件夹：缓存超过 2 万项就清掉（文件改过的靠修改时间识别，不用每次都清）。
pub fn onNavigate(self: *App) void {
    if (self.props.map.count() > 20_000) clearMap(&self.props, self.gpa);
}

/// 第 `idx` 项在属性列 `kind` 里显示什么；还没读到就排队，先返回空。
pub fn cellText(self: *App, kind: columns.Kind, idx: u32, buf: *[40]u16) []const u16 {
    const a = self.list.items.items(.attrs)[idx];
    if (a.DIRECTORY) return &.{};
    var pb: [core.path.max_len + 1]u16 = undefined;
    const full = self.fullPathZ(&pb, idx) orelse return &.{};
    const s = self.list.items.slice();
    const mtime = s.items(.mtime)[idx];
    const size = s.items(.size)[idx];
    const need = wanted(self);
    if (self.props.map.getPtr(full)) |e| {
        if (e.mtime == mtime and e.size == size and covers(e.want, need)) {
            if (!e.done) return &.{};
            return format(e.props, kind, buf);
        }
        // 文件改过或者要的列变多了：重读（结果回来前先显示旧的）
        const old_done = e.done;
        e.mtime = mtime;
        e.size = size;
        e.want = need;
        e.done = false;
        enqueue(self, full, need);
        return if (old_done) format(e.props, kind, buf) else &.{};
    }
    const key = self.gpa.dupe(u16, full) catch return &.{};
    self.props.map.put(self.gpa, key, .{ .mtime = mtime, .size = size, .want = need }) catch {
        self.gpa.free(key);
        return &.{};
    };
    enqueue(self, full, need);
    return &.{};
}

fn format(p: mediaprops.Props, kind: columns.Kind, buf: *[40]u16) []const u16 {
    return switch (kind) {
        .dimensions => if (p.size) |sz| core.mediainfo.formatSize(buf, sz) else &.{},
        .duration => if (p.duration_ms) |ms| core.mediainfo.formatDuration(buf, ms) else &.{},
        .authors => p.authors orelse &.{},
        .title => p.title orelse &.{},
        .tags => p.tags orelse &.{},
        else => &.{},
    };
}

fn enqueue(self: *App, full: []const u16, want: Want) void {
    const s = &self.props;
    const path = self.gpa.dupeSentinel(u16, full, 0) catch return;
    const name_off = if (std.mem.lastIndexOfScalar(u16, full, '\\')) |i| i + 1 else 0;
    win32.AcquireSRWLockExclusive(&s.lock);
    defer win32.ReleaseSRWLockExclusive(&s.lock);
    s.queue.append(self.gpa, .{ .path = path, .name_off = name_off, .want = want }) catch {
        self.gpa.free(path);
        return;
    };
    if (s.thread == null) {
        s.thread = std.Thread.spawn(.{ .stack_size = 512 * 1024 }, worker, .{ s, self.gpa, self.hwnd }) catch null;
    }
    win32.WakeAllConditionVariable(&s.cond);
}

fn worker(s: *State, gpa: std.mem.Allocator, hwnd: win32.HWND) void {
    // 属性处理程序是 COM 组件
    _ = win32.CoInitializeEx(null, win32.COINIT_APARTMENTTHREADED | win32.COINIT_DISABLE_OLE1DDE);
    defer win32.CoUninitialize();
    while (true) {
        win32.AcquireSRWLockExclusive(&s.lock);
        while (s.queue.items.len == 0 and !s.stop) _ = win32.SleepConditionVariableSRW(&s.cond, &s.lock, win32.INFINITE, 0);
        if (s.stop) {
            win32.ReleaseSRWLockExclusive(&s.lock);
            return;
        }
        const r = s.queue.pop().?; // 后进先出：先读刚露出来的行
        win32.ReleaseSRWLockExclusive(&s.lock);

        var props: mediaprops.Props = .{};
        mediaprops.read(gpa, r.path.ptr, r.path[r.name_off..], r.want, &props);

        win32.AcquireSRWLockExclusive(&s.lock);
        s.results.append(gpa, .{ .path = r.path, .want = r.want, .props = props }) catch {
            gpa.free(r.path);
            props.deinit(gpa);
        };
        const post = !s.posted;
        s.posted = true;
        win32.ReleaseSRWLockExclusive(&s.lock);
        if (post and !win32.PostMessageW(hwnd, WM_PROPS, 0, 0).toBool()) {
            win32.AcquireSRWLockExclusive(&s.lock);
            s.posted = false;
            win32.ReleaseSRWLockExclusive(&s.lock);
        }
    }
}

/// WM_PROPS：把读好的并进缓存。
pub fn onResults(self: *App) void {
    const s = &self.props;
    win32.AcquireSRWLockExclusive(&s.lock);
    var res = s.results;
    s.results = .empty;
    s.posted = false;
    win32.ReleaseSRWLockExclusive(&s.lock);
    defer res.deinit(self.gpa);
    for (res.items) |*r| {
        defer self.gpa.free(r.path);
        const e = self.props.map.getPtr(r.path) orelse {
            r.props.deinit(self.gpa);
            continue;
        };
        if (!covers(r.want, e.want)) { // 读的时候要的列比现在少：等后面那次
            r.props.deinit(self.gpa);
            continue;
        }
        e.props.deinit(self.gpa);
        e.props = r.props;
        e.done = true;
    }
    self.invalidate();
}
