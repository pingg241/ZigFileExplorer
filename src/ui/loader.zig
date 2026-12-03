//! 后台扫描：UI 线程永远不做磁盘 I/O。
//!
//! 每次导航启动一个扫描线程（generation 加一）。线程扫完后把结果用 PostMessageW 投递回窗口；
//! UI 收到后如果 generation 已经过期（用户又切走了）就直接丢弃。正在扫描的大目录会在每批
//! 64 KiB 之间检查 generation，过期即中止，不会浪费磁盘带宽。

const std = @import("std");
const core = @import("core");
const win32 = @import("../platform/win/win32.zig");
const dirscan = @import("../platform/win/dirscan.zig");
const foldersize = @import("../platform/win/foldersize.zig");
const ntdll = std.os.windows.ntdll;

pub const WM_SCAN_DONE = win32.WM_APP + 1;
/// 有子文件夹的大小算好了（wParam：1 = 全部算完、这是最后一条，界面处理完释放 lParam 指向的 SizeBatch）
pub const WM_DIRSIZE = win32.WM_APP + 13;

/// 已经知道大小的子文件夹（静默刷新时从旧列表带过来，不再重算）。
pub const Known = struct { name: []const u16, bytes: u64 };

/// 扫完之后接着在同一个后台线程里算子文件夹大小（foldersize.zig）。
pub const SizeBatch = struct {
    owner: *const Loader,
    gen: u32,
    /// 要算的子文件夹：条目下标、名字（拥有内存）、结果
    idx: []u32,
    names: [][]u16,
    totals: []foldersize.Total,
    /// 扫描出的列表有多少项（界面据此确认还是那份列表）
    list_len: usize,
    nt_path: []u16,
    posted: std.atomic.Value(bool) = .init(false),
    /// 界面已经填进列表的（只在 UI 线程用）
    applied: std.DynamicBitSetUnmanaged = .{},

    pub fn destroy(b: *SizeBatch, gpa: std.mem.Allocator) void {
        for (b.names) |n| gpa.free(n);
        gpa.free(b.names);
        gpa.free(b.idx);
        gpa.free(b.totals);
        gpa.free(b.nt_path);
        b.applied.deinit(gpa);
        gpa.destroy(b);
    }
};

pub const Result = struct {
    /// 发起扫描的那个 Loader（双栏时两栏各有一个，结果据此送回对应的栏）
    owner: *const Loader,
    gen: u32,
    /// 被扫描的 Win32 路径（拥有内存）。
    path: []u16,
    list: core.entries.List = .{},
    err: ?dirscan.Error = null,
    elapsed_ns: u64 = 0,
    /// 其中排序用的时间（elapsed_ns 包括它）
    sort_ns: u64 = 0,
    sort_key: core.entries.SortKey,
    sort_dir: core.entries.Direction,
    /// 要不要算子文件夹大小；`known` 里的直接用（拥有内存）
    sizes: bool = false,
    known: std.ArrayList(Known) = .empty,
    /// 哪些条目（子文件夹）的大小已知（UI 拿走）
    dir_known: std.DynamicBitSetUnmanaged = .{},

    fn freeKnown(r: *Result, gpa: std.mem.Allocator) void {
        for (r.known.items) |k| gpa.free(k.name);
        r.known.deinit(gpa);
        r.known = .empty;
    }

    pub fn destroy(r: *Result, gpa: std.mem.Allocator) void {
        r.freeKnown(gpa);
        r.dir_known.deinit(gpa);
        r.list.deinit(gpa);
        gpa.free(r.path);
        gpa.destroy(r);
    }
};

pub const Loader = struct {
    gpa: std.mem.Allocator,
    hwnd: win32.HWND,
    generation: std.atomic.Value(u32) = .init(0),

    /// 开始扫描 `path`（规范化的 Win32 路径）。旧的扫描会自动作废。
    /// `sizes`：扫完后接着算子文件夹大小（`known` 里的直接用）。
    pub fn start(self: *Loader, path: []const u16, key: core.entries.SortKey, dir: core.entries.Direction, sizes: bool, known: []const Known) !u32 {
        const gen = self.generation.fetchAdd(1, .monotonic) + 1;
        const r = try self.gpa.create(Result);
        errdefer self.gpa.destroy(r);
        r.* = .{ .owner = self, .gen = gen, .path = try self.gpa.dupe(u16, path), .sort_key = key, .sort_dir = dir, .sizes = sizes };
        errdefer self.gpa.free(r.path);
        errdefer r.freeKnown(self.gpa);
        if (sizes) for (known) |k| {
            const n = try self.gpa.dupe(u16, k.name);
            r.known.append(self.gpa, .{ .name = n, .bytes = k.bytes }) catch |e| {
                self.gpa.free(n);
                return e;
            };
        };
        const thread = try std.Thread.spawn(.{ .stack_size = 256 * 1024 }, run, .{ self, r });
        thread.detach();
        return gen;
    }

    /// 让当前所有扫描失效（例如切到“此电脑”视图）。
    pub fn invalidate(self: *Loader) void {
        _ = self.generation.fetchAdd(1, .monotonic);
    }

    pub fn currentGeneration(self: *const Loader) u32 {
        return self.generation.load(.monotonic);
    }

    pub fn isCurrent(self: *const Loader, gen: u32) bool {
        return self.currentGeneration() == gen;
    }

    fn run(self: *Loader, r: *Result) void {
        const t0 = qpc();
        var batch: ?*SizeBatch = null;
        scanInto(self, r, &batch) catch |e| {
            r.err = e;
        };
        r.elapsed_ns = qpcElapsedNs(t0);
        // 即使已经过期也投递：由 UI 线程统一释放，避免两边都要处理所有权。
        if (!win32.PostMessageW(self.hwnd, WM_SCAN_DONE, r.gen, @bitCast(@intFromPtr(r))).toBool()) {
            r.destroy(self.gpa); // 窗口已经没了
            if (batch) |b| b.destroy(self.gpa);
            return;
        }
        // r 已经归界面了；子文件夹大小接着在这个线程里算
        const b = batch orelse return;
        foldersize.run(self.gpa, b.nt_path, b.names, b.totals, .{ .current = &self.generation, .mine = b.gen }, .{ .ctx = b, .f = notifySize }, 0) catch {};
        if (!win32.PostMessageW(self.hwnd, WM_DIRSIZE, 1, @bitCast(@intFromPtr(b))).toBool()) b.destroy(self.gpa);
    }

    fn notifySize(ctx: *anyopaque, _: usize) void {
        const b: *SizeBatch = @ptrCast(@alignCast(ctx));
        if (b.posted.swap(true, .acq_rel)) return; // 界面还没处理上一条：它会一起取走
        _ = win32.PostMessageW(b.owner.hwnd, WM_DIRSIZE, 0, @bitCast(@intFromPtr(b)));
    }

    /// 已知大小的子文件夹直接填进列表；其余的做成 SizeBatch。
    fn prepareSizes(self: *Loader, r: *Result, nt_path: []const u16) !?*SizeBatch {
        const n = r.list.len();
        try r.dir_known.resize(self.gpa, n, false);
        var known: std.HashMapUnmanaged([]const u16, u64, NameCtx, 80) = .empty;
        defer known.deinit(self.gpa);
        for (r.known.items) |k| try known.put(self.gpa, k.name, k.bytes);
        const attrs = r.list.items.items(.attrs);
        const sizes = r.list.items.items(.size);
        var idx: std.ArrayList(u32) = .empty;
        defer idx.deinit(self.gpa);
        for (0..n) |i| {
            const a = attrs[i];
            if (!a.DIRECTORY or a.REPARSE_POINT) continue;
            if (known.get(r.list.name(@intCast(i)))) |bytes| {
                sizes[i] = bytes;
                r.dir_known.set(i);
                continue;
            }
            try idx.append(self.gpa, @intCast(i));
        }
        if (idx.items.len == 0) return null;
        const b = try self.gpa.create(SizeBatch);
        errdefer self.gpa.destroy(b);
        const names = try self.gpa.alloc([]u16, idx.items.len);
        var made: usize = 0;
        errdefer {
            for (names[0..made]) |nm| self.gpa.free(nm);
            self.gpa.free(names);
        }
        for (idx.items, names) |i, *nm| {
            nm.* = try self.gpa.dupe(u16, r.list.name(i));
            made += 1;
        }
        const totals = try self.gpa.alloc(foldersize.Total, idx.items.len);
        errdefer self.gpa.free(totals);
        @memset(totals, .{});
        const ntp = try self.gpa.dupe(u16, nt_path);
        errdefer self.gpa.free(ntp);
        var applied: std.DynamicBitSetUnmanaged = try .initEmpty(self.gpa, idx.items.len);
        errdefer applied.deinit(self.gpa);
        b.* = .{ .owner = self, .gen = r.gen, .idx = try idx.toOwnedSlice(self.gpa), .names = names, .totals = totals, .list_len = n, .nt_path = ntp, .applied = applied };
        return b;
    }

    fn scanInto(self: *Loader, r: *Result, batch: *?*SizeBatch) dirscan.Error!void {
        const buf = try self.gpa.alignedAlloc(u8, .@"8", dirscan.buffer_size);
        defer self.gpa.free(buf);
        var nt_buf: [core.path.max_len + 8]u16 = undefined;
        const nt = core.path.toNt(&nt_buf, r.path) catch |e| return switch (e) {
            error.NotAbsolute => error.BadPathName,
            error.NameTooLong => error.NameTooLong,
        };
        try dirscan.scan(self.gpa, nt, &r.list, buf[0..dirscan.buffer_size], .{
            .current = &self.generation,
            .mine = r.gen,
        });
        if (r.sizes) batch.* = self.prepareSizes(r, nt) catch null;
        r.freeKnown(self.gpa);
        // 排序也在后台线程做完，UI 拿到就能直接画。
        const t1 = qpc();
        try r.list.sort(self.gpa, r.sort_key, r.sort_dir);
        r.sort_ns = qpcElapsedNs(t1);
    }
};

const NameCtx = struct {
    pub fn hash(_: NameCtx, k: []const u16) u64 {
        return std.hash.Wyhash.hash(0, std.mem.sliceAsBytes(k));
    }
    pub fn eql(_: NameCtx, a: []const u16, b: []const u16) bool {
        return std.mem.eql(u16, a, b);
    }
};

fn qpc() i64 {
    var v: i64 = 0;
    _ = ntdll.RtlQueryPerformanceCounter(&v);
    return v;
}

fn qpcElapsedNs(start: i64) u64 {
    var freq: i64 = 1;
    _ = ntdll.RtlQueryPerformanceFrequency(&freq);
    const ticks: u64 = @intCast(@max(0, qpc() - start));
    return @intCast(@as(u128, ticks) * std.time.ns_per_s / @as(u64, @intCast(freq)));
}
