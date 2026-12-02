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
    /// 有一次读取还没回来
    queued: bool = true,
    /// props 是读出来的（可能是文件改之前的，queued 时正在重读）
    done: bool = false,
    props: mediaprops.Props = .{},
};

const Req = struct {
    path: [:0]u16,
    name_off: usize,
    want: Want,
    /// 先改这一项属性再读（详细信息窗格里改的；text 是自己的内存）
    edit: ?mediaprops.Edit = null,
};

const Res = struct {
    path: [:0]u16,
    want: Want,
    props: mediaprops.Props,
    /// 改属性的结果（HRESULT；没改为 null）
    write_hr: ?i32 = null,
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
    /// 后台线程正在读的个数（取出来还没放进结果）
    inflight: u32 = 0,
    // ---- 只在界面线程用
    /// 按属性列排着、还有值没读到：全部读完后重排一次（边读边排会让行跳来跳去）
    sort_wait: bool = false,
    thread: ?std.Thread = null,

    pub fn deinit(s: *State, gpa: std.mem.Allocator) void {
        if (s.thread) |t| {
            win32.AcquireSRWLockExclusive(&s.lock);
            s.stop = true;
            win32.WakeAllConditionVariable(&s.cond);
            win32.ReleaseSRWLockExclusive(&s.lock);
            t.join();
        }
        for (s.queue.items) |r| {
            gpa.free(r.path);
            if (r.edit) |e| gpa.free(e.text);
        }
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
        .dimensions, .duration, .authors, .title, .tags, .rating => true,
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
        .rating => .{ .rating = true },
        else => .{},
    };
}

fn orWant(a: Want, b: Want) Want {
    return @bitCast(@as(u8, @bitCast(a)) | @as(u8, @bitCast(b)));
}

/// 现在打开的属性列（加上正在按它排序、分组的属性列）一共要哪些。
fn wanted(self: *const App) Want {
    var w: Want = .{};
    for (self.columns.slice()) |c| w = orWant(w, wantOf(c.kind));
    if (kindOfSort(self.sort_key)) |k| w = orWant(w, wantOf(k));
    if (kindOfGroup(self.group_by)) |k| w = orWant(w, wantOf(k));
    return w;
}

pub fn kindOfGroup(key: core.groups.Key) ?columns.Kind {
    return switch (key) {
        .dimensions => .dimensions,
        .duration => .duration,
        .authors => .authors,
        .title => .title,
        .tags => .tags,
        .rating => .rating,
        else => null,
    };
}

fn kindOfSort(key: core.entries.SortKey) ?columns.Kind {
    return switch (key) {
        .dimensions => .dimensions,
        .duration => .duration,
        .authors => .authors,
        .title => .title,
        .tags => .tags,
        .rating => .rating,
        else => null,
    };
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

/// 第 `idx` 项的缓存项；没有、过期（文件改过）或要的列变多了就排队去读。文件夹返回 null。
fn ensure(self: *App, idx: u32, need: Want) ?*Entry {
    const s = self.list.items.slice();
    if (s.items(.attrs)[idx].DIRECTORY) return null;
    var pb: [core.path.max_len + 1]u16 = undefined;
    const full = self.fullPathZ(&pb, idx) orelse return null;
    const mtime = s.items(.mtime)[idx];
    const size = s.items(.size)[idx];
    const gop = self.props.map.getOrPut(self.gpa, full) catch return null;
    if (!gop.found_existing) {
        gop.key_ptr.* = self.gpa.dupe(u16, full) catch {
            self.props.map.removeByPtr(gop.key_ptr);
            return null;
        };
        gop.value_ptr.* = .{ .mtime = mtime, .size = size, .want = need };
        enqueue(self, full, need);
        return gop.value_ptr;
    }
    const e = gop.value_ptr;
    if (e.mtime != mtime or e.size != size or !covers(e.want, need)) {
        // 结果回来前先显示旧的
        e.mtime = mtime;
        e.size = size;
        e.want = need;
        e.queued = true;
        enqueue(self, full, need);
    }
    return e;
}

/// 第 `idx` 项在属性列 `kind` 里显示什么；还没读到就排队，先返回空。
pub fn cellText(self: *App, kind: columns.Kind, idx: u32, buf: *[40]u16) []const u16 {
    const e = ensure(self, idx, wanted(self)) orelse return &.{};
    return if (e.done) format(e.props, kind, buf) else &.{};
}

/// 详细信息窗格：选中的这一项的全部属性（还没读到返回 null，读到后窗口会重画）。
pub fn detail(self: *App, idx: u32) ?mediaprops.Props {
    const all: Want = .{ .size = true, .duration = true, .authors = true, .title = true, .tags = true, .rating = true };
    const e = ensure(self, idx, orWant(all, wanted(self))) orelse return null;
    return if (e.done) e.props else null;
}

/// 按属性列排序要的值（和条目下标对应）。用完调 `free`。
pub const SortVals = struct {
    ext: core.entries.Ext = .{},
    num: []u64 = &.{},
    text: [][]const u16 = &.{},

    pub fn free(v: SortVals, gpa: std.mem.Allocator) void {
        gpa.free(v.num);
        gpa.free(v.text);
    }
};

/// 取所有条目的属性值（文字值借用缓存里的，排完之前别动缓存）。还没读到的排队去读，
/// 记下 sort_wait，全部读完后 `onResults` 再重排一次。
pub fn sortVals(self: *App) SortVals {
    const kind = kindOfSort(self.sort_key) orelse return .{};
    var missing = false;
    const v = valsOf(self, kind, &missing);
    self.props.sort_wait = self.props.sort_wait or missing;
    return v;
}

/// 按属性列分组要的值：每个条目的 `groups.Value`（文字借用缓存里的；尺寸的文字是格式化好的，放进 `arena`）。
/// 还没读到的排队去读，记下 sort_wait，读完后 `onResults` 重排、重新分组。
pub fn groupVals(self: *App, kind: columns.Kind, arena: std.mem.Allocator) ?[]core.groups.Value {
    const n = self.list.len();
    const need = wanted(self);
    const out = arena.alloc(core.groups.Value, n) catch return null;
    var missing = false;
    for (out, 0..) |*o, i| {
        const idx: u32 = @intCast(i);
        const e = ensure(self, idx, need);
        const ready = if (e) |x| x.done and !x.queued else true;
        if (!ready) missing = true;
        const p: mediaprops.Props = if (e != null and ready) e.?.props else .{};
        o.* = switch (kind) {
            .dimensions => if (p.size) |sz| blk: {
                var buf: [40]u16 = undefined;
                const txt = arena.dupe(u16, core.mediainfo.formatSize(&buf, sz)) catch return null;
                break :blk .{ .has = true, .num = std.math.mul(u64, sz.w, sz.h) catch std.math.maxInt(u64), .text = txt };
            } else .{ .has = false },
            .duration => if (p.duration_ms) |ms| .{ .has = true, .num = ms } else .{ .has = false },
            .rating => blk: {
                const stars = mediaprops.starsOfRating(p.rating orelse 0);
                break :blk if (stars == 0) .{ .has = false } else .{ .has = true, .num = stars };
            },
            else => blk: {
                var buf: [40]u16 = undefined;
                const txt = format(p, kind, &buf); // 文字类直接返回缓存里的，不用 buf
                break :blk if (txt.len == 0) .{ .has = false } else .{ .has = true, .text = txt };
            },
        };
    }
    self.props.sort_wait = self.props.sort_wait or missing;
    return out;
}

/// 分组标题：第 `idx` 项的属性值（文字类直接借用缓存）。
pub fn groupLabel(self: *App, kind: columns.Kind, idx: u32, buf: *[40]u16) []const u16 {
    var pb: [core.path.max_len + 1]u16 = undefined;
    const full = self.fullPathZ(&pb, idx) orelse return &.{};
    const e = self.props.map.getPtr(full) orelse return &.{};
    if (!e.done) return &.{};
    return format(e.props, kind, buf);
}

fn valsOf(self: *App, kind: columns.Kind, missing_out: *bool) SortVals {
    const n = self.list.len();
    const need = wanted(self);
    var v: SortVals = .{};
    const numeric = kind == .dimensions or kind == .duration or kind == .rating;
    if (numeric) {
        v.num = self.gpa.alloc(u64, n) catch return .{};
        v.ext.num = v.num;
    } else {
        v.text = self.gpa.alloc([]const u16, n) catch return .{};
        v.ext.text = v.text;
    }
    var missing = false;
    for (0..n) |i| {
        const idx: u32 = @intCast(i);
        const e = ensure(self, idx, need);
        const ready = if (e) |x| x.done and !x.queued else true; // 文件夹：没有值
        if (!ready) missing = true;
        const p: mediaprops.Props = if (e != null and ready) e.?.props else .{};
        if (numeric) {
            v.num[i] = switch (kind) {
                .dimensions => if (p.size) |sz| std.math.mul(u64, sz.w, sz.h) catch core.entries.ext_missing - 1 else core.entries.ext_missing,
                .rating => if (p.rating) |r| (if (r > 0) r else core.entries.ext_missing) else core.entries.ext_missing,
                else => p.duration_ms orelse core.entries.ext_missing,
            };
        } else {
            v.text[i] = (switch (kind) {
                .authors => p.authors,
                .title => p.title,
                else => p.tags,
            }) orelse &.{};
        }
    }
    missing_out.* = missing;
    return v;
}

pub fn format(p: mediaprops.Props, kind: columns.Kind, buf: *[40]u16) []const u16 {
    return switch (kind) {
        .dimensions => if (p.size) |sz| core.mediainfo.formatSize(buf, sz) else &.{},
        .duration => if (p.duration_ms) |ms| core.mediainfo.formatDuration(buf, ms) else &.{},
        .authors => p.authors orelse &.{},
        .title => p.title orelse &.{},
        .tags => p.tags orelse &.{},
        .rating => starsText(buf, mediaprops.starsOfRating(p.rating orelse 0)),
        else => &.{},
    };
}

/// 详细信息窗格里改了第 `idx` 项的一个属性：交给后台线程写（属性处理程序可能要重写整个文件），
/// 写完再读一遍放回缓存；写不进去时在状态栏说一声。
pub fn write(self: *App, idx: u32, edit: mediaprops.Edit) void {
    var pb: [core.path.max_len + 1]u16 = undefined;
    const full = self.fullPathZ(&pb, idx) orelse return;
    var e = edit;
    e.text = self.gpa.dupe(u16, edit.text) catch return;
    const all: Want = .{ .size = true, .duration = true, .authors = true, .title = true, .tags = true, .rating = true };
    if (!enqueueEdit(self, full, orWant(all, wanted(self)), e)) self.gpa.free(e.text);
}

/// 分级显示成五颗星（实心的是得到的星数）；没有分级显示空。
fn starsText(buf: *[40]u16, n: u32) []const u16 {
    if (n == 0) return &.{};
    for (0..5) |i| buf[i] = if (i < n) 0x2605 else 0x2606; // ★ ☆
    return buf[0..5];
}

fn enqueue(self: *App, full: []const u16, want: Want) void {
    _ = enqueueEdit(self, full, want, null);
}

fn enqueueEdit(self: *App, full: []const u16, want: Want, edit: ?mediaprops.Edit) bool {
    const s = &self.props;
    const path = self.gpa.dupeSentinel(u16, full, 0) catch return false;
    const name_off = if (std.mem.lastIndexOfScalar(u16, full, '\\')) |i| i + 1 else 0;
    win32.AcquireSRWLockExclusive(&s.lock);
    defer win32.ReleaseSRWLockExclusive(&s.lock);
    s.queue.append(self.gpa, .{ .path = path, .name_off = name_off, .want = want, .edit = edit }) catch {
        self.gpa.free(path);
        return false;
    };
    if (s.thread == null) {
        s.thread = std.Thread.spawn(.{ .stack_size = 512 * 1024 }, worker, .{ s, self.gpa, self.hwnd }) catch null;
    }
    win32.WakeAllConditionVariable(&s.cond);
    return true;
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
        s.inflight += 1;
        win32.ReleaseSRWLockExclusive(&s.lock);

        var write_hr: ?i32 = null;
        if (r.edit) |e| {
            write_hr = mediaprops.write(r.path.ptr, e);
            gpa.free(e.text);
        }
        var props: mediaprops.Props = .{};
        mediaprops.read(gpa, r.path.ptr, r.path[r.name_off..], r.want, &props);

        win32.AcquireSRWLockExclusive(&s.lock);
        s.inflight -= 1;
        s.results.append(gpa, .{ .path = r.path, .want = r.want, .props = props, .write_hr = write_hr }) catch {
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
    const idle = s.queue.items.len == 0 and s.inflight == 0;
    win32.ReleaseSRWLockExclusive(&s.lock);
    defer res.deinit(self.gpa);
    for (res.items) |*r| {
        defer self.gpa.free(r.path);
        if (r.write_hr) |hr| if (hr < 0) {
            self.setNotice("改不了这个文件的属性（0x{X:0>8}）：这种文件没有能写属性的处理程序，或者文件是只读的 / 正被别的程序打开", .{@as(u32, @bitCast(hr))}, true);
        };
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
        e.queued = false;
    }
    if (idle and s.sort_wait and (kindOfSort(self.sort_key) != null or kindOfGroup(self.group_by) != null)) {
        s.sort_wait = false;
        return self.resort();
    }
    self.invalidate();
}
