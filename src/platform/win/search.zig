//! 在一个文件夹里递归搜索文件名（搜索框）。不依赖 Windows Search 索引，也不需要管理员权限。
//!
//! 做法和快速删除（fastdelete.zig）同一套：
//!   * NtQueryDirectoryFile 一次拿 64 KiB 条目，直接在内核缓冲区上匹配名字，不复制不匹配的条目；
//!   * 子目录用“父目录句柄 + 单个名字”打开，不拼完整路径、不经过 Win32 路径解析；
//!   * 子目录分给多个线程并行枚举（后进先出 = 深度优先，同时打开的句柄数有限）；
//!   * 不进入重解析点（目录联接、符号链接），避免绕圈和跑到别的盘上——和资源管理器的搜索一致。
//! 命中的条目以“相对搜索根的路径”作为名字存进 entries.List，界面直接显示，打开/删除/复制时
//! 和普通列表一样用“当前文件夹 + 名字”拼出完整路径。
//!
//! 结果分批交给界面：每个线程攒够一批（或扫完）就合并进共享的 `Sink`，并投递一条消息（合并投递）。

const std = @import("std");
const windows = std.os.windows;
const ntdll = windows.ntdll;
const core = @import("core");
const win32 = @import("win32.zig");
const nt = @import("nt.zig");

const HANDLE = windows.HANDLE;
const scan_buf_size = 64 * 1024;
const max_threads = 16;
const flush_every = 256;

/// 两个线程共享的结果池。
pub const Sink = struct {
    /// null：不通知（基准测试里用）
    hwnd: ?win32.HWND,
    msg: u32,
    gen: u32,
    lock: win32.SRWLOCK = .{},
    /// 新找到、界面还没取走的结果
    batch: core.entries.List = .{},
    posted: bool = false,
    dirs: std.atomic.Value(u64) = .init(0),
    denied: std.atomic.Value(u64) = .init(0),

    fn merge(s: *Sink, gpa: std.mem.Allocator, local: *core.entries.List) void {
        if (local.len() == 0) return;
        const items = local.items.slice();
        win32.AcquireSRWLockExclusive(&s.lock);
        for (0..local.len()) |i| {
            const name = local.name(@intCast(i));
            s.batch.append(gpa, name, .{
                .attrs = items.items(.attrs)[i],
                .size = items.items(.size)[i],
                .mtime = items.items(.mtime)[i],
                .reparse_tag = items.items(.reparse_tag)[i],
            }) catch break;
        }
        const post = !s.posted;
        s.posted = true;
        win32.ReleaseSRWLockExclusive(&s.lock);
        local.deinit(gpa);
        local.* = .{};
        if (post) if (s.hwnd) |h| {
            _ = win32.PostMessageW(h, s.msg, s.gen, 0);
        };
    }

    /// 界面线程取走目前为止的结果（调用方负责 deinit）。
    pub fn take(s: *Sink) core.entries.List {
        win32.AcquireSRWLockExclusive(&s.lock);
        defer win32.ReleaseSRWLockExclusive(&s.lock);
        const out = s.batch;
        s.batch = .{};
        s.posted = false;
        return out;
    }
};

pub const Cancel = struct {
    current: *const std.atomic.Value(u32),
    mine: u32,

    fn requested(c: Cancel) bool {
        return c.current.load(.monotonic) != c.mine;
    }
};

const Node = struct {
    handle: HANDLE,
    /// 相对搜索根的路径（根本身为空）
    rel: []u16,
    /// 1（自己的枚举）+ 还没打开的子目录数：子目录要用这个句柄打开
    refs: std.atomic.Value(u32),
};

const Job = struct {
    parent: ?*Node,
    /// 子目录相对搜索根的路径（拥有内存，交给 Node）
    rel: []u16,
};

const Ctx = struct {
    gpa: std.mem.Allocator,
    root_nt: []const u16,
    matcher: *const core.search.Matcher,
    sink: *Sink,
    cancel: Cancel,
    lock: win32.SRWLOCK = .{},
    cond: win32.CONDITION_VARIABLE = .{},
    jobs: std.ArrayList(Job) = .empty,
    /// 已入队还没做完的任务数；降到 0 就全部完成
    outstanding: usize = 0,

    fn push(c: *Ctx, job: Job) !void {
        win32.AcquireSRWLockExclusive(&c.lock);
        defer win32.ReleaseSRWLockExclusive(&c.lock);
        try c.jobs.append(c.gpa, job);
        c.outstanding += 1;
        win32.WakeConditionVariable(&c.cond);
    }

    fn worker(c: *Ctx, buf: *align(8) [scan_buf_size]u8) void {
        var local: core.entries.List = .{};
        defer {
            c.sink.merge(c.gpa, &local);
            local.deinit(c.gpa);
        }
        while (true) {
            win32.AcquireSRWLockExclusive(&c.lock);
            while (c.jobs.items.len == 0 and c.outstanding > 0) {
                _ = win32.SleepConditionVariableSRW(&c.cond, &c.lock, win32.INFINITE, 0);
            }
            const job = c.jobs.pop() orelse {
                win32.ReleaseSRWLockExclusive(&c.lock);
                return; // 没有任务、也没有在做的任务：结束
            };
            win32.ReleaseSRWLockExclusive(&c.lock);

            c.runJob(job, buf, &local);

            win32.AcquireSRWLockExclusive(&c.lock);
            c.outstanding -= 1;
            const all_done = c.outstanding == 0;
            win32.ReleaseSRWLockExclusive(&c.lock);
            if (all_done) win32.WakeAllConditionVariable(&c.cond);
        }
    }

    fn unref(c: *Ctx, node: *Node) void {
        if (node.refs.fetchSub(1, .acq_rel) == 1) {
            nt.close(node.handle);
            c.gpa.free(node.rel);
            c.gpa.destroy(node);
        }
    }

    fn runJob(c: *Ctx, job: Job, buf: *align(8) [scan_buf_size]u8, local: *core.entries.List) void {
        const name = if (job.parent) |_| job.rel[(if (std.mem.lastIndexOfScalar(u16, job.rel, '\\')) |i| i + 1 else 0)..] else c.root_nt;
        const opened = if (c.cancel.requested()) null else nt.open(
            if (job.parent) |p| p.handle else null,
            name,
            .{ .SPECIFIC = .{ .FILE_DIRECTORY = .{ .LIST = true, .TRAVERSE = true } } },
            .OPEN,
            .{ .dir = true, .no_follow = true, .backup = true },
            .{},
        );
        if (job.parent) |p| c.unref(p);
        const h = if (opened) |o| switch (o) {
            .ok => |h| h,
            .err => |rc| {
                if (rc == .ACCESS_DENIED) _ = c.sink.denied.fetchAdd(1, .monotonic);
                c.gpa.free(job.rel);
                return;
            },
        } else {
            c.gpa.free(job.rel);
            return;
        };
        const node = c.gpa.create(Node) catch {
            nt.close(h);
            c.gpa.free(job.rel);
            return;
        };
        node.* = .{ .handle = h, .rel = job.rel, .refs = .init(1) };
        defer c.unref(node);
        _ = c.sink.dirs.fetchAdd(1, .monotonic);

        var iosb: windows.IO_STATUS_BLOCK = undefined;
        var restart = true;
        while (!c.cancel.requested()) {
            const rc = ntdll.NtQueryDirectoryFile(h, null, null, null, &iosb, buf, scan_buf_size, core.dirinfo.info_class, .FALSE, null, .fromBool(restart));
            restart = false;
            if (rc != .SUCCESS or iosb.Information == 0) break;
            var it: core.dirinfo.Iterator = .init(buf[0..iosb.Information]);
            while (it.next() catch break) |e| {
                const descend = e.attrs.DIRECTORY and !e.attrs.REPARSE_POINT;
                const hit = c.matcher.matches(e.name);
                if (!descend and !hit) continue;
                const rel = joinRel(c.gpa, node.rel, e.name) catch continue;
                if (hit) {
                    local.append(c.gpa, rel, .{ .attrs = e.attrs, .size = e.size, .mtime = e.mtime, .reparse_tag = e.reparse_tag }) catch {};
                }
                if (descend) {
                    _ = node.refs.fetchAdd(1, .monotonic);
                    c.push(.{ .parent = node, .rel = rel }) catch {
                        _ = node.refs.fetchSub(1, .monotonic);
                        c.gpa.free(rel);
                    };
                } else {
                    c.gpa.free(rel);
                }
            }
            if (local.len() >= flush_every) c.sink.merge(c.gpa, local);
        }
    }
};

fn joinRel(gpa: std.mem.Allocator, parent: []const u16, name: []align(1) const u16) ![]u16 {
    const sep: usize = if (parent.len > 0) 1 else 0;
    const out = try gpa.alloc(u16, parent.len + sep + name.len);
    @memcpy(out[0..parent.len], parent);
    if (sep == 1) out[parent.len] = '\\';
    for (out[parent.len + sep ..], name) |*d, s| d.* = s;
    return out;
}

/// 在 `root_nt`（NT 路径）下递归搜索。阻塞到搜完或被取消；结果陆续进入 `sink`。
/// `threads` 为 0 时自动（CPU 核数，最多 8）。
pub fn run(gpa: std.mem.Allocator, root_nt: []const u16, matcher: *const core.search.Matcher, sink: *Sink, cancel: Cancel, threads: u32) !void {
    const n_threads: usize = if (threads != 0) @min(threads, max_threads) else @min(8, @max(1, std.Thread.getCpuCount() catch 1));
    const bufs = try gpa.alignedAlloc(u8, .@"8", n_threads * scan_buf_size);
    defer gpa.free(bufs);

    var ctx: Ctx = .{ .gpa = gpa, .root_nt = root_nt, .matcher = matcher, .sink = sink, .cancel = cancel };
    defer ctx.jobs.deinit(gpa);
    try ctx.push(.{ .parent = null, .rel = try gpa.alloc(u16, 0) });

    var threads_buf: [max_threads]std.Thread = undefined;
    var spawned: usize = 0;
    defer for (threads_buf[0..spawned]) |t| t.join();
    while (spawned + 1 < n_threads) : (spawned += 1) {
        const b: *align(8) [scan_buf_size]u8 = @alignCast(bufs[(spawned + 1) * scan_buf_size ..][0..scan_buf_size]);
        threads_buf[spawned] = std.Thread.spawn(.{ .stack_size = 128 * 1024 }, Ctx.worker, .{ &ctx, b }) catch break;
    }
    ctx.worker(bufs[0..scan_buf_size]);
}
