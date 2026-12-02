//! 图库（Windows 11 资源管理器导航窗格里“主文件夹”下面那个）：把“图片”库里所有文件夹（没有图片库就用“图片”文件夹）
//! 里的照片和视频，连同各层子文件夹里的，合在一起按时间从新到旧列出来，按月份分组，默认大图标。
//!
//! 找文件用搜索同一套东西（platform/win/search.zig，有卷索引时直接在内存里找，否则多线程 NT 枚举），
//! 条件就是 `kind:picture kind:video`；每个文件夹一个 Sink，结果陆续进来，名字拼成完整路径（和库视图一样）。
//! 资源管理器的图库按“拍摄日期”排，这里按修改日期（拍摄日期要逐个读 EXIF，留给属性列）。

const std = @import("std");
const core = @import("core");
const win32 = @import("../platform/win/win32.zig");
const search = @import("../platform/win/search.zig");
const libraries = @import("../platform/win/libraries.zig");
const App = @import("App.zig");

const L = std.unicode.utf8ToUtf16LeStringLiteral;

/// 在 `App.path` 里的写法
pub const path = L("图库");
pub const WM_GALLERY = win32.WM_APP + 31; // 有新结果（wParam = 代号）
pub const WM_GALLERY_DONE = win32.WM_APP + 32; // 找完（lParam = *Job）
const max_roots = 16;

pub const State = struct {
    gen: std.atomic.Value(u32) = .init(0),
    job: ?*Job = null,
    running: bool = false,
    t0: i64 = 0,
    /// 静默刷新（删除、改名之后）：等结果全到了再按名字找回选中项和滚动位置
    apply_at_done: bool = false,

    pub fn deinit(s: *State) void {
        _ = s.gen.fetchAdd(1, .monotonic); // 还在找的尽快停下；Job 由它自己的完成消息释放
    }
};

pub fn isGalleryPath(p: []const u16) bool {
    return std.mem.eql(u16, p, path);
}

pub fn active(self: *const App) bool {
    return isGalleryPath(self.path.items);
}

pub const Job = struct {
    gpa: std.mem.Allocator,
    gen: u32,
    current: *const std.atomic.Value(u32),
    hwnd: win32.HWND,
    roots: [][]u16,
    sinks: []search.Sink,
    matcher: core.search.Matcher,

    fn destroy(j: *Job) void {
        for (j.sinks) |*s| {
            var b = s.take();
            b.deinit(j.gpa);
        }
        for (j.roots) |r| j.gpa.free(r);
        j.gpa.free(j.roots);
        j.gpa.free(j.sinks);
        j.matcher.deinit(j.gpa);
        j.gpa.destroy(j);
    }

    fn run(j: *Job) void {
        const cancel: search.Cancel = .{ .current = j.current, .mine = j.gen };
        var nt_buf: [core.path.max_len + 8]u16 = undefined;
        for (j.roots, j.sinks) |root, *sink| {
            if (j.current.load(.monotonic) != j.gen) break;
            const nt = core.path.toNt(&nt_buf, root) catch continue;
            if (!search.runIndexed(j.gpa, nt, &j.matcher, sink, cancel))
                search.run(j.gpa, nt, &j.matcher, sink, cancel, 0) catch {};
        }
        if (!win32.PostMessageW(j.hwnd, WM_GALLERY_DONE, j.gen, @bitCast(@intFromPtr(j))).toBool()) j.destroy();
    }
};

/// 图库包含哪些文件夹：图片库里的（默认保存位置在前），没有图片库就是“图片”文件夹。
fn roots(self: *App, gpa: std.mem.Allocator) ![][]u16 {
    var out: std.ArrayList([]u16) = .empty;
    errdefer {
        for (out.items) |r| gpa.free(r);
        out.deinit(gpa);
    }
    if (libraries.picturesLibrary(&self.libs)) |lib| {
        for (lib.folders) |f| {
            if (out.items.len >= max_roots) break;
            // 一个文件夹在另一个里面：只留外面那个（不然同一张图出现两次）
            var nested = false;
            for (lib.folders) |g| {
                if (g.ptr == f.ptr or g.len >= f.len) continue;
                if (App.startsWithIgnoreCase(f, g) and (f[g.len] == '\\' or g[g.len - 1] == '\\')) nested = true;
            }
            if (!nested) try out.append(gpa, try gpa.dupe(u16, f));
        }
    }
    if (out.items.len == 0) {
        var buf: [core.path.max_len]u16 = undefined;
        if (libraries.picturesFolder(&buf)) |p| try out.append(gpa, try gpa.dupe(u16, p));
    }
    return out.toOwnedSlice(gpa);
}

/// 换到别的地方时：让还在找的停下（结果来了也不要了）。
pub fn clear(self: *App) void {
    const st = &self.gallery;
    if (st.job == null and !st.running) return;
    _ = st.gen.fetchAdd(1, .monotonic);
    st.job = null;
    st.running = false;
}

pub fn load(self: *App) !void {
    clear(self);
    const st = &self.gallery;
    const gen = st.gen.fetchAdd(1, .monotonic) + 1;
    self.list.deinit(self.gpa);
    self.list = .{ .show_all = false };
    try self.resetSelection();
    st.apply_at_done = self.keep_scroll != null;
    if (!st.apply_at_done) self.applyAfterLoad();
    self.status = .loading;
    self.invalidate();

    const gpa = self.gpa;
    const rs = try roots(self, gpa);
    if (rs.len == 0) {
        gpa.free(rs);
        self.status = .idle;
        return self.setNotice("找不到“图片”文件夹", .{}, true);
    }
    const job = gpa.create(Job) catch |e| {
        for (rs) |r| gpa.free(r);
        gpa.free(rs);
        return e;
    };
    const sinks = gpa.alloc(search.Sink, rs.len) catch |e| {
        for (rs) |r| gpa.free(r);
        gpa.free(rs);
        gpa.destroy(job);
        return e;
    };
    for (sinks) |*s| s.* = .{ .hwnd = self.hwnd, .msg = WM_GALLERY, .gen = gen };
    const ck = win32.searchClock();
    const matcher = (core.search.Matcher.initWith(gpa, L("kind:picture kind:video"), .{ .now = ck.now, .bias = ck.bias }) catch null) orelse {
        for (rs) |r| gpa.free(r);
        gpa.free(rs);
        gpa.free(sinks);
        gpa.destroy(job);
        return error.OutOfMemory;
    };
    job.* = .{ .gpa = gpa, .gen = gen, .current = &st.gen, .hwnd = self.hwnd, .roots = rs, .sinks = sinks, .matcher = matcher };
    const t = std.Thread.spawn(.{ .stack_size = 256 * 1024 }, Job.run, .{job}) catch {
        job.destroy();
        self.status = .idle;
        return self.setNotice("无法开始列出图库", .{}, true);
    };
    t.detach();
    st.job = job;
    st.running = true;
    st.t0 = qpc();
}

/// WM_GALLERY：新结果接到列表末尾（找完再排序）。
pub fn onResults(self: *App, gen: usize) void {
    const job = self.gallery.job orelse return;
    if (job.gen != gen) return;
    take(self, job);
    self.invalidate();
}

fn take(self: *App, job: *Job) void {
    const before = self.list.len();
    var full: [core.path.max_len]u16 = undefined;
    for (job.roots, job.sinks) |root, *sink| {
        var batch = sink.take();
        defer batch.deinit(self.gpa);
        const s = batch.items.slice();
        for (0..batch.len()) |i| {
            const p = core.path.join(&full, root, batch.name(@intCast(i))) catch continue;
            self.list.append(self.gpa, p, .{
                .attrs = s.items(.attrs)[i],
                .size = s.items(.size)[i],
                .mtime = s.items(.mtime)[i],
                .ctime = s.items(.ctime)[i],
                .atime = s.items(.atime)[i],
                .reparse_tag = s.items(.reparse_tag)[i],
            }) catch break;
        }
    }
    const after = self.list.len();
    if (after == before) return;
    self.list.appendRows(self.gpa, before) catch return;
    self.selected.resize(self.gpa, after, false) catch {};
    if (self.focus == null and self.list.rows() > 0) {
        self.focus = 0;
        self.anchor = 0;
    }
}

/// WM_GALLERY_DONE：收尾、排序、分组。
pub fn onDone(self: *App, job: *Job) void {
    defer job.destroy();
    if (self.gallery.job != job) return;
    take(self, job);
    self.gallery.job = null;
    self.gallery.running = false;
    const focus_idx: ?u32 = if (self.focus) |row| self.list.order.items[row] else null;
    self.sortList() catch {};
    if (focus_idx) |want| self.focus = @intCast(std.mem.indexOfScalar(u32, self.list.order.items, want) orelse 0);
    self.anchor = self.focus;
    self.status = .{ .ok = .{ .elapsed_ns = @intFromFloat(@max(0, msSince(self.gallery.t0)) * std.time.ns_per_ms) } };
    if (self.gallery.apply_at_done) {
        self.gallery.apply_at_done = false;
        self.applyAfterLoad();
    }
    self.invalidate();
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
