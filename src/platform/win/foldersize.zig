//! 文件夹大小：一次算出一个文件夹里每个子文件夹的总大小（详细信息视图“大小”列里的文件夹）。
//!
//! 资源管理器不显示文件夹大小，要看只能逐个打开属性（属性页在一个线程里一层层 FindFirstFile）。
//! 这里和搜索（search.zig）、快速删除同一套做法：
//!   * NtQueryDirectoryFile 一次拿 64 KiB 条目，只把大小加起来，不复制名字；
//!   * 子目录用“父目录句柄 + 名字”打开；
//!   * 所有子文件夹下面的目录放进同一个任务栈，多个线程一起做（后进先出 = 深度优先），
//!     一个特别大的子文件夹也能用上所有线程；
//!   * 每个子文件夹记着自己还有几个目录没做完，降到 0 就算好了，马上通知界面（不用等全部做完）；
//!   * 不进入重解析点（目录联接、符号链接），和资源管理器属性页的统计一致；
//!   * 大小用文件的逻辑大小（EndOfFile），和属性页的“大小”一致；硬链接按出现次数算（属性页也是）。

const std = @import("std");
const windows = std.os.windows;
const ntdll = windows.ntdll;
const core = @import("core");
const win32 = @import("win32.zig");
const nt = @import("nt.zig");

const HANDLE = windows.HANDLE;
const scan_buf_size = 64 * 1024;
const max_threads = 16;

/// 一个子文件夹的结果。`done` 置位之后其余字段不再变。
pub const Total = struct {
    bytes: std.atomic.Value(u64) = .init(0),
    files: std.atomic.Value(u64) = .init(0),
    dirs: std.atomic.Value(u64) = .init(0),
    /// 还没枚举完的目录数（含自己）
    pending: std.atomic.Value(u32) = .init(1),
    done: std.atomic.Value(bool) = .init(false),
    /// 有目录打不开（权限不够等），总数偏小
    partial: std.atomic.Value(bool) = .init(false),
};

pub const Cancel = struct {
    current: *const std.atomic.Value(u32),
    mine: u32,

    fn requested(c: Cancel) bool {
        return c.current.load(.monotonic) != c.mine;
    }
};

/// 某个子文件夹算好了（在工作线程里调用，要快）。
pub const Notify = struct {
    ctx: *anyopaque,
    f: *const fn (ctx: *anyopaque, root: usize) void,
};

const Node = struct {
    handle: HANDLE,
    /// 1（自己的枚举）+ 还没打开的子目录数
    refs: std.atomic.Value(u32),
};

const Job = struct {
    parent: *Node,
    /// 名字（拥有内存）
    name: []u16,
    root: u32,
};

const Ctx = struct {
    gpa: std.mem.Allocator,
    totals: []Total,
    cancel: Cancel,
    notify: ?Notify,
    lock: win32.SRWLOCK = .{},
    cond: win32.CONDITION_VARIABLE = .{},
    jobs: std.ArrayList(Job) = .empty,
    outstanding: usize = 0,

    fn push(c: *Ctx, job: Job) !void {
        win32.AcquireSRWLockExclusive(&c.lock);
        defer win32.ReleaseSRWLockExclusive(&c.lock);
        try c.jobs.append(c.gpa, job);
        c.outstanding += 1;
        win32.WakeConditionVariable(&c.cond);
    }

    fn worker(c: *Ctx, buf: *align(8) [scan_buf_size]u8) void {
        while (true) {
            win32.AcquireSRWLockExclusive(&c.lock);
            while (c.jobs.items.len == 0 and c.outstanding > 0) {
                _ = win32.SleepConditionVariableSRW(&c.cond, &c.lock, win32.INFINITE, 0);
            }
            const job = c.jobs.pop() orelse {
                win32.ReleaseSRWLockExclusive(&c.lock);
                return;
            };
            win32.ReleaseSRWLockExclusive(&c.lock);

            c.runJob(job, buf);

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
            c.gpa.destroy(node);
        }
    }

    /// 这个子文件夹下又做完了一个目录。
    fn finishOne(c: *Ctx, root: u32) void {
        const t = &c.totals[root];
        if (t.pending.fetchSub(1, .acq_rel) == 1) {
            t.done.store(true, .release);
            if (c.notify) |n| n.f(n.ctx, root);
        }
    }

    fn runJob(c: *Ctx, job: Job, buf: *align(8) [scan_buf_size]u8) void {
        defer c.finishOne(job.root);
        const t = &c.totals[job.root];
        const opened = if (c.cancel.requested()) null else nt.open(
            job.parent.handle,
            job.name,
            .{ .SPECIFIC = .{ .FILE_DIRECTORY = .{ .LIST = true, .TRAVERSE = true } } },
            .OPEN,
            .{ .dir = true, .no_follow = true, .backup = true },
            .{},
        );
        c.gpa.free(job.name);
        c.unref(job.parent);
        const h = if (opened) |o| switch (o) {
            .ok => |h| h,
            .err => {
                t.partial.store(true, .monotonic);
                return;
            },
        } else return;
        const node = c.gpa.create(Node) catch {
            nt.close(h);
            t.partial.store(true, .monotonic);
            return;
        };
        node.* = .{ .handle = h, .refs = .init(1) };
        defer c.unref(node);

        var bytes: u64 = 0;
        var files: u64 = 0;
        var dirs: u64 = 0;
        defer {
            _ = t.bytes.fetchAdd(bytes, .monotonic);
            _ = t.files.fetchAdd(files, .monotonic);
            _ = t.dirs.fetchAdd(dirs, .monotonic);
        }
        var iosb: windows.IO_STATUS_BLOCK = undefined;
        var restart = true;
        while (!c.cancel.requested()) {
            const rc = ntdll.NtQueryDirectoryFile(h, null, null, null, &iosb, buf, scan_buf_size, core.dirinfo.info_class, .FALSE, null, .fromBool(restart));
            restart = false;
            if (rc != .SUCCESS or iosb.Information == 0) break;
            var it: core.dirinfo.Iterator = .init(buf[0..iosb.Information]);
            while (it.next() catch break) |e| {
                if (!e.attrs.DIRECTORY) {
                    bytes += e.size;
                    files += 1;
                    continue;
                }
                dirs += 1;
                if (e.attrs.REPARSE_POINT) continue;
                const name = c.gpa.alloc(u16, e.name.len) catch {
                    t.partial.store(true, .monotonic);
                    continue;
                };
                for (name, e.name) |*d, s| d.* = s;
                _ = node.refs.fetchAdd(1, .monotonic);
                _ = t.pending.fetchAdd(1, .monotonic);
                c.push(.{ .parent = node, .name = name, .root = job.root }) catch {
                    _ = node.refs.fetchSub(1, .monotonic);
                    _ = t.pending.fetchSub(1, .monotonic);
                    c.gpa.free(name);
                    t.partial.store(true, .monotonic);
                };
            }
        }
    }
};

/// 算 `parent_nt`（NT 路径）下面 `names` 这些子文件夹各自的总大小，结果写进 `totals`（和 `names` 一一对应，
/// 调用前初始化成默认值）。阻塞到全部算完或被取消。`threads` 为 0 时自动（CPU 核数，最多 8）。
pub fn run(gpa: std.mem.Allocator, parent_nt: []const u16, names: []const []const u16, totals: []Total, cancel: Cancel, notify: ?Notify, threads: u32) !void {
    std.debug.assert(names.len == totals.len);
    if (names.len == 0) return;
    const parent_h = switch (nt.open(null, parent_nt, .{ .SPECIFIC = .{ .FILE_DIRECTORY = .{ .LIST = true, .TRAVERSE = true } } }, .OPEN, .{ .dir = true, .backup = true }, .{})) {
        .ok => |h| h,
        .err => return error.OpenFailed,
    };
    const n_threads: usize = if (threads != 0) @min(threads, max_threads) else @min(8, @max(1, std.Thread.getCpuCount() catch 1));
    const bufs = try gpa.alignedAlloc(u8, .@"8", n_threads * scan_buf_size);
    defer gpa.free(bufs);

    var ctx: Ctx = .{ .gpa = gpa, .totals = totals, .cancel = cancel, .notify = notify };
    defer ctx.jobs.deinit(gpa);
    const root = try gpa.create(Node);
    root.* = .{ .handle = parent_h, .refs = .init(1) };
    // 倒着入栈：后进先出，于是按列表顺序（通常就是屏幕上从上到下）先算前面的
    var i = names.len;
    while (i > 0) {
        i -= 1;
        const name = gpa.dupe(u16, names[i]) catch {
            totals[i].partial.store(true, .monotonic);
            ctx.finishOne(@intCast(i));
            continue;
        };
        _ = root.refs.fetchAdd(1, .monotonic);
        ctx.push(.{ .parent = root, .name = name, .root = @intCast(i) }) catch {
            _ = root.refs.fetchSub(1, .monotonic);
            gpa.free(name);
            totals[i].partial.store(true, .monotonic);
            ctx.finishOne(@intCast(i));
        };
    }
    ctx.unref(root);

    var threads_buf: [max_threads]std.Thread = undefined;
    var spawned: usize = 0;
    defer for (threads_buf[0..spawned]) |th| th.join();
    while (spawned + 1 < n_threads) : (spawned += 1) {
        const b: *align(8) [scan_buf_size]u8 = @alignCast(bufs[(spawned + 1) * scan_buf_size ..][0..scan_buf_size]);
        threads_buf[spawned] = std.Thread.spawn(.{ .stack_size = 128 * 1024 }, Ctx.worker, .{ &ctx, b }) catch break;
    }
    ctx.worker(bufs[0..scan_buf_size]);
}
