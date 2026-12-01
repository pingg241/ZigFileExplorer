//! 快速永久删除（Shift+Delete）：多线程、NT 原生、相对句柄、POSIX 删除语义。
//!
//! 和 SHFileOperation / IFileOperation / DeleteFileW 的差别：
//!   * 枚举用 NtQueryDirectoryFile 一次拿 64 KiB 条目，删除时用父目录句柄 + 单个名字打开，
//!     不拼完整路径，也不经过 Win32 路径转换。
//!   * POSIX 删除语义：名字立刻从目录消失，父目录马上为空，不需要像传统语义那样等句柄关闭、
//!     遇到“目录不为空”再重试。
//!   * 子目录分发给多个工作线程并行处理（后进先出，深度优先，控制同时打开的句柄数）。
//!   * 每个子目录的句柄保持打开，直到它的所有子孙删完；最后一个完成的线程负责删除它，
//!     再把完成向上传递，没有全局屏障。
//!
//! 安全性（最重要）：所有打开都带 FILE_OPEN_REPARSE_POINT，重解析点（符号链接、目录联接、
//! 挂载点、云文件占位符）只删除链接本身，**绝不进入**链接指向的目录。测试里专门验证了这一点。
//!
//! 是否真的比系统 API 快，见 src/bench.zig 在 Windows CI 上的实测对比。

const std = @import("std");
const windows = std.os.windows;
const ntdll = windows.ntdll;
const core = @import("core");
const win32 = @import("win32.zig");
const nt = @import("nt.zig");

const HANDLE = windows.HANDLE;
const NTSTATUS = windows.NTSTATUS;

pub const Options = struct {
    /// 0 = 自动（CPU 核数，最多 8）。1 = 单线程，只用调用线程。
    threads: u32 = 0,
    mode: nt.DeleteMode = .posix,
    /// 置为非 0 即请求取消：已经开始的条目会删完，剩下的保留。
    cancel: ?*const std.atomic.Value(u32) = null,
};

/// 进度和结果，所有字段都可以被别的线程（比如 UI）随时读取。
pub const Stats = struct {
    files: std.atomic.Value(u64) = .init(0),
    dirs: std.atomic.Value(u64) = .init(0),
    failed: std.atomic.Value(u64) = .init(0),
    /// 第一个失败的 NTSTATUS（0 = 没有失败）。
    first_error: std.atomic.Value(u32) = .init(0),

    fn fail(s: *Stats, rc: NTSTATUS) void {
        _ = s.failed.fetchAdd(1, .monotonic);
        _ = s.first_error.cmpxchgStrong(0, @backingInt(rc), .monotonic, .monotonic);
    }

    pub fn firstError(s: *const Stats) ?NTSTATUS {
        const v = s.first_error.load(.monotonic);
        return if (v == 0) null else @fromBackingInt(@intCast(v));
    }
};

pub const Error = error{ OutOfMemory, OpenContainerFailed };

/// 删除 `container_nt`（NT 路径，如 \??\C:\x）下名为 `names` 的这些条目（文件、目录或链接）。
/// 阻塞直到全部完成；单个条目失败不会中止其余条目，失败数和第一个错误记录在 `stats`。
pub fn deleteItems(
    gpa: std.mem.Allocator,
    container_nt: []const u16,
    names: []const []const u16,
    opts: Options,
    stats: *Stats,
) Error!void {
    const container = switch (nt.open(null, container_nt, .{
        .SPECIFIC = .{ .FILE_DIRECTORY = .{ .LIST = true, .TRAVERSE = true } },
    }, .OPEN, .{ .dir = true, .backup = true }, .{})) {
        .ok => |h| h,
        .err => return error.OpenContainerFailed,
    };
    defer nt.close(container);

    const n_threads: usize = if (opts.threads != 0) @min(opts.threads, max_threads) else @min(8, std.Thread.getCpuCount() catch 1);
    // 每个线程一块 64 KiB 扫描缓冲区，一次分配好：之后任何线程都不会因为缺缓冲区而罢工。
    const bufs = try gpa.alignedAlloc(u8, .@"8", scan_buf_size * n_threads);
    defer gpa.free(bufs);

    var ctx: Ctx = .{ .gpa = gpa, .opts = opts, .stats = stats };
    defer ctx.jobs.deinit(gpa);
    // 容器本身是“根节点”：它不会被删除，它的 pending 归零就代表全部完成。
    var root: Node = .{ .handle = container, .parent = null, .pending = .init(1) };

    for (names) |name| {
        // 顶层条目不知道是文件还是目录（列表可能已过期），交给工作线程打开后再判断。
        const owned = gpa.dupe(u16, name) catch {
            stats.fail(.NO_MEMORY);
            continue;
        };
        _ = root.pending.fetchAdd(1, .monotonic);
        ctx.push(.{ .parent = &root, .name = owned, .kind = .unknown }) catch {
            _ = root.pending.fetchSub(1, .monotonic);
            gpa.free(owned);
            stats.fail(.NO_MEMORY);
        };
    }

    var threads: [max_threads]std.Thread = undefined;
    var spawned: usize = 0;
    defer for (threads[0..spawned]) |t| t.join();
    while (spawned + 1 < n_threads) : (spawned += 1) {
        const b: *align(8) [scan_buf_size]u8 = @alignCast(bufs[(spawned + 1) * scan_buf_size ..][0..scan_buf_size]);
        threads[spawned] = std.Thread.spawn(.{ .stack_size = 128 * 1024 }, Ctx.worker, .{ &ctx, b }) catch break;
    }
    // 调用线程也干活；它的那一份“pending”在这里释放，表示顶层条目都已入队。
    ctx.nodeDone(&root);
    ctx.worker(bufs[0..scan_buf_size]);
}

const max_threads = 16;

const Kind = enum { unknown, dir };

const Job = struct {
    parent: *Node,
    name: []u16,
    kind: Kind,
};

const Node = struct {
    handle: HANDLE,
    parent: ?*Node,
    /// 1（自己的枚举）+ 尚未完成的子目录数。
    pending: std.atomic.Value(u32),
};

const Ctx = struct {
    gpa: std.mem.Allocator,
    opts: Options,
    stats: *Stats,
    lock: win32.SRWLOCK = .{},
    cond: win32.CONDITION_VARIABLE = .{},
    jobs: std.ArrayList(Job) = .empty,
    done: bool = false,

    fn canceled(c: *const Ctx) bool {
        const f = c.opts.cancel orelse return false;
        return f.load(.monotonic) != 0;
    }

    fn push(c: *Ctx, job: Job) error{OutOfMemory}!void {
        win32.AcquireSRWLockExclusive(&c.lock);
        defer win32.ReleaseSRWLockExclusive(&c.lock);
        try c.jobs.append(c.gpa, job);
        win32.WakeConditionVariable(&c.cond);
    }

    fn worker(c: *Ctx, buf: *align(8) [scan_buf_size]u8) void {
        while (true) {
            win32.AcquireSRWLockExclusive(&c.lock);
            while (c.jobs.items.len == 0 and !c.done) {
                _ = win32.SleepConditionVariableSRW(&c.cond, &c.lock, win32.INFINITE, 0);
            }
            const job = c.jobs.pop() orelse {
                win32.ReleaseSRWLockExclusive(&c.lock);
                return; // done 且队列已空
            };
            win32.ReleaseSRWLockExclusive(&c.lock);
            c.runJob(job, buf);
        }
    }

    fn finish(c: *Ctx) void {
        win32.AcquireSRWLockExclusive(&c.lock);
        c.done = true;
        win32.ReleaseSRWLockExclusive(&c.lock);
        win32.WakeAllConditionVariable(&c.cond);
    }

    fn runJob(c: *Ctx, job: Job, buf: *align(8) [scan_buf_size]u8) void {
        defer c.gpa.free(job.name);
        if (c.canceled()) return c.nodeDone(job.parent);

        const dir_access: windows.ACCESS_MASK = .{
            .STANDARD = .{ .RIGHTS = .{ .DELETE = true } },
            .SPECIFIC = .{ .FILE_DIRECTORY = .{ .LIST = true, .TRAVERSE = true } },
        };
        const open_opts: nt.Opts = .{ .no_follow = true, .backup = true };

        if (job.kind == .unknown) {
            // 顶层条目：先只要 DELETE + 读属性打开，看清楚是什么
            const h = switch (nt.open(job.parent.handle, job.name, .{
                .STANDARD = .{ .RIGHTS = .{ .DELETE = true } },
                .SPECIFIC = .{ .FILE = .{ .READ_ATTRIBUTES = true } },
            }, .OPEN, open_opts, .{})) {
                .ok => |h| h,
                .err => |rc| {
                    c.stats.fail(rc);
                    return c.nodeDone(job.parent);
                },
            };
            const info = nt.attributeTag(h);
            const attrs: windows.FILE.ATTRIBUTE = if (info) |i| @bitCast(i.FileAttributes) else .{};
            if (!(attrs.DIRECTORY and !attrs.REPARSE_POINT)) {
                // 文件或任意重解析点：删除条目本身
                c.deleteOpened(h, false, job.parent.handle, job.name);
                return c.nodeDone(job.parent);
            }
            nt.close(h);
        }

        // 真正的目录：带 LIST 权限再打开一次，DIRECTORY_FILE + OPEN_REPARSE_POINT 保证不跟随链接。
        var dir_opts = open_opts;
        dir_opts.dir = true;
        const h = switch (nt.open(job.parent.handle, job.name, dir_access, .OPEN, dir_opts, .{})) {
            .ok => |h| h,
            .err => |rc| {
                c.stats.fail(rc);
                return c.nodeDone(job.parent);
            },
        };
        const node = c.gpa.create(Node) catch {
            nt.close(h);
            c.stats.fail(.NO_MEMORY);
            return c.nodeDone(job.parent);
        };
        node.* = .{ .handle = h, .parent = job.parent, .pending = .init(1) };
        c.enumerate(node, buf);
        c.nodeDone(node);
    }

    /// 枚举一个目录：文件和链接当场删掉，子目录入队。
    fn enumerate(c: *Ctx, node: *Node, buf: *align(8) [scan_buf_size]u8) void {
        var iosb: windows.IO_STATUS_BLOCK = undefined;
        var restart = true;
        while (!c.canceled()) {
            const rc = ntdll.NtQueryDirectoryFile(node.handle, null, null, null, &iosb, buf, scan_buf_size, core.dirinfo.info_class, .FALSE, null, .fromBool(restart));
            restart = false;
            switch (rc) {
                .SUCCESS => {},
                .NO_MORE_FILES => return,
                else => return c.stats.fail(rc),
            }
            if (iosb.Information == 0) return;
            var it: core.dirinfo.Iterator = .init(buf[0..iosb.Information]);
            while (it.next() catch return c.stats.fail(.FILE_CORRUPT_ERROR)) |e| {
                // 名字指向扫描缓冲区，在本批处理完之前一直有效。复制到对齐的栈缓冲区里给 UNICODE_STRING 用。
                var name_buf: [256]u16 = undefined;
                if (e.name.len > name_buf.len) {
                    c.stats.fail(.NAME_TOO_LONG);
                    continue;
                }
                const name = name_buf[0..e.name.len];
                for (name, e.name) |*d, s| d.* = s;

                if (e.attrs.DIRECTORY and !e.attrs.REPARSE_POINT) {
                    _ = node.pending.fetchAdd(1, .monotonic);
                    const owned = c.gpa.dupe(u16, name) catch {
                        _ = node.pending.fetchSub(1, .monotonic);
                        c.stats.fail(.NO_MEMORY);
                        continue;
                    };
                    c.push(.{ .parent = node, .name = owned, .kind = .dir }) catch {
                        c.gpa.free(owned);
                        _ = node.pending.fetchSub(1, .monotonic);
                        c.stats.fail(.NO_MEMORY);
                    };
                } else {
                    c.deleteLeaf(node.handle, name);
                }
            }
        }
    }

    /// 删除文件或链接本身。不带 DIRECTORY_FILE / NON_DIRECTORY_FILE：目录联接也是“目录”，一样能删。
    fn deleteLeaf(c: *Ctx, dir: HANDLE, name: []const u16) void {
        const h = switch (nt.open(dir, name, .{
            .STANDARD = .{ .RIGHTS = .{ .DELETE = true } },
        }, .OPEN, .{ .no_follow = true, .backup = true }, .{})) {
            .ok => |h| h,
            .err => |rc| return c.stats.fail(rc),
        };
        c.deleteOpened(h, false, dir, name);
    }

    /// 标记删除并关闭句柄。
    fn deleteOpened(c: *Ctx, h: HANDLE, is_dir: bool, parent: HANDLE, name: []const u16) void {
        var rc = nt.markDelete(h, c.opts.mode);
        nt.close(h);
        if (rc == .CANNOT_DELETE) rc = retryReadOnly(parent, name, c.opts.mode);
        if (rc == .SUCCESS) {
            _ = (if (is_dir) &c.stats.dirs else &c.stats.files).fetchAdd(1, .monotonic);
        } else {
            c.stats.fail(rc);
        }
    }

    /// 一个节点的一份 pending 完成。归零时删除该目录，再向上传递。
    fn nodeDone(c: *Ctx, first: *Node) void {
        var node = first;
        while (node.pending.fetchSub(1, .acq_rel) == 1) {
            const parent = node.parent orelse return c.finish(); // 根节点（容器）：全部完成
            var rc = nt.markDelete(node.handle, c.opts.mode);
            // 传统语义下，刚删掉的子项可能被杀毒软件等短暂占用，名字还没消失：稍等重试几次。
            var tries: u5 = 0;
            while (rc == .DIRECTORY_NOT_EMPTY and tries < 5 and c.opts.mode == .legacy) : (tries += 1) {
                win32.Sleep(@as(u32, 1) << tries);
                rc = nt.markDelete(node.handle, c.opts.mode);
            }
            nt.close(node.handle);
            if (rc == .SUCCESS) {
                _ = c.stats.dirs.fetchAdd(1, .monotonic);
            } else {
                c.stats.fail(rc);
            }
            c.gpa.destroy(node);
            node = parent;
        }
    }
};

/// 旧系统（不支持 IGNORE_READONLY_ATTRIBUTE）上的只读文件：去掉只读属性后再删一次。
fn retryReadOnly(dir: HANDLE, name: []const u16, mode: nt.DeleteMode) NTSTATUS {
    const h = switch (nt.open(dir, name, .{
        .STANDARD = .{ .RIGHTS = .{ .DELETE = true } },
        .SPECIFIC = .{ .FILE = .{ .READ_ATTRIBUTES = true, .WRITE_ATTRIBUTES = true } },
    }, .OPEN, .{ .no_follow = true, .backup = true }, .{})) {
        .ok => |h| h,
        .err => |rc| return rc,
    };
    defer nt.close(h);
    const rc = nt.clearReadOnly(h);
    if (rc != .SUCCESS) return rc;
    return nt.markDelete(h, mode);
}

const scan_buf_size = 64 * 1024;
