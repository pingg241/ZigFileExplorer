//! 多线程复制：目录树并行展开，单个文件交给系统的 CopyFile2。
//!
//! 为什么单文件仍用 CopyFile2，而不是自己读写：
//!   CopyFile2 会走 SMB 服务器端复制、ODX（存储卸载）、ReFS / Dev Drive 的块克隆，并保留
//!   备用数据流、扩展属性、属性位和时间——这些自己写读写循环都做不到，大文件也不会更快
//!   （见 src/bench.zig 第 4 节的实测）。
//! 慢的部分是“一个文件接一个文件”：资源管理器（IFileOperation）对每个文件还要做大量
//! Shell 层的工作。这里把目录遍历和小文件复制分给多个线程同时做，这才是小文件多时的瓶颈。
//!
//! 链接：符号链接按链接本身复制（COPY_FILE_COPY_SYMLINK），目录联接 / 目录符号链接也按
//! 重解析点本身复制（COPY_FILE_DIRECTORY | COPY_FILE_OPEN_AND_COPY_REPARSE_POINT），绝不进入，
//! 不会因为链接成环而无限复制。
//!
//! 路径：内部一律用 NT 形式 `\??\C:\x`；给 CopyFile2 时把第二个字符换成 `\` 就是
//! Win32 长路径形式 `\\?\C:\x`，不受 MAX_PATH 限制。

const std = @import("std");
const windows = std.os.windows;
const ntdll = windows.ntdll;
const core = @import("core");
const win32 = @import("win32.zig");
const nt = @import("nt.zig");

/// 目标里已经有同名文件时。
pub const Exists = enum {
    /// 记为失败（ERROR_FILE_EXISTS），不覆盖
    fail,
    /// 替换（目标是只读 / 隐藏 / 系统文件时先去掉这几个属性再替换）
    overwrite,
    /// 跳过，记进 `Stats.skipped`
    skip,
};

pub const Options = struct {
    /// 0 = 自动（CPU 核数，最多 8）。1 = 只用调用线程。
    threads: u32 = 0,
    exists: Exists = .fail,
    /// 只有允许合并的任务才进入已经存在的目标目录。
    merge_existing_dirs: bool = true,
    /// 额外的 CopyFile2 标志（比如 COPY_FILE_NO_BUFFERING）。
    copy_flags: u32 = 0,
    cancel: ?*const std.atomic.Value(u32) = null,
    /// 非 0 = 暂停：正在复制的文件停在当前块之后，没开始的文件等着
    pause: ?*const std.atomic.Value(u32) = null,
    /// 统计已复制的字节数（CopyFile2 的进度回调，每块调用一次）。基准测速时关掉，和以前一样。
    track_bytes: bool = true,
};

pub const Stats = struct {
    files: std.atomic.Value(u64) = .init(0),
    dirs: std.atomic.Value(u64) = .init(0),
    links: std.atomic.Value(u64) = .init(0),
    failed: std.atomic.Value(u64) = .init(0),
    /// 目标已存在、按 `Exists.skip` 跳过的文件
    skipped: std.atomic.Value(u64) = .init(0),
    /// 已经写到目标的字节数（含正在复制的文件已完成的部分）
    bytes: std.atomic.Value(u64) = .init(0),
    /// 第一个失败的 Win32 错误码（0 = 没有失败）。
    first_error: std.atomic.Value(u32) = .init(0),

    pub fn fail(s: *Stats, code: u32) void {
        _ = s.failed.fetchAdd(1, .monotonic);
        _ = s.first_error.cmpxchgStrong(0, if (code == 0) 1 else code, .monotonic, .monotonic);
    }

    /// 一个文件没复制成：把它已经算进 `bytes` 的那部分减回去。
    fn unadd(s: *Stats, p: *const Progress) void {
        if (p.counted > 0) _ = s.bytes.fetchSub(p.counted, .monotonic);
    }

    pub fn firstError(s: *const Stats) ?u32 {
        const v = s.first_error.load(.monotonic);
        return if (v == 0) null else v;
    }
};

pub const Error = error{ OutOfMemory, NameTooLong, NotAbsolute };

/// 把 `src_dir`（Win32 绝对路径）下名为 `names` 的条目复制到 `dst_dir` 下同名位置。
/// 阻塞直到全部完成；单个条目失败不影响其余条目。目标里已存在的目录会合并进去。
pub fn copyItems(
    gpa: std.mem.Allocator,
    src_dir: []const u16,
    dst_dir: []const u16,
    names: []const []const u16,
    opts: Options,
    stats: *Stats,
) Error!void {
    return copyItemsAs(gpa, src_dir, dst_dir, names, names, opts, stats);
}

/// 同上，但第 i 项在目标里叫 `dst_names[i]`（“保留两者”时改了名的那些）。
pub fn copyItemsAs(
    gpa: std.mem.Allocator,
    src_dir: []const u16,
    dst_dir: []const u16,
    names: []const []const u16,
    dst_names: []const []const u16,
    opts: Options,
    stats: *Stats,
) Error!void {
    std.debug.assert(names.len == dst_names.len);
    var sb: [core.path.max_len + 8]u16 = undefined;
    var db: [core.path.max_len + 8]u16 = undefined;
    const src_nt = try core.path.toNt(&sb, src_dir);
    const dst_nt = try core.path.toNt(&db, dst_dir);

    const n_threads: usize = if (opts.threads != 0) @min(opts.threads, max_threads) else @min(8, std.Thread.getCpuCount() catch 1);
    const bufs = try gpa.alignedAlloc(u8, .@"8", scan_buf_size * n_threads);
    defer gpa.free(bufs);

    var ctx: Ctx = .{ .gpa = gpa, .opts = opts, .stats = stats };
    defer ctx.jobs.deinit(gpa);

    // 顶层的文件打成一个批次，目录各自成为一个任务
    var files: Batch = .{};
    defer files.names.deinit(gpa);
    var path_buf: [core.path.max_len + 1]u16 = undefined;
    for (names, dst_names) |name, dst_name| {
        const full = joinZ(&path_buf, src_nt, name) orelse {
            stats.fail(@backingInt(windows.Win32Error.FILENAME_EXCED_RANGE));
            continue;
        };
        const attrs = win32.GetFileAttributesW(win32Form(full));
        if (attrs == win32.INVALID_FILE_ATTRIBUTES) {
            stats.fail(@backingInt(windows.GetLastError()));
            continue;
        }
        if (attrs & attr_dir != 0 and attrs & attr_reparse == 0) {
            ctx.pushDirAs(src_nt, dst_nt, name, dst_name) catch stats.fail(@backingInt(windows.Win32Error.NOT_ENOUGH_MEMORY));
        } else if (!std.mem.eql(u16, name, dst_name)) {
            ctx.pushOne(src_nt, dst_nt, name, dst_name) catch stats.fail(@backingInt(windows.Win32Error.NOT_ENOUGH_MEMORY));
        } else {
            files.add(gpa, name) catch stats.fail(@backingInt(windows.Win32Error.NOT_ENOUGH_MEMORY));
        }
    }
    if (files.count > 0) {
        ctx.pushFiles(src_nt, dst_nt, &files) catch stats.fail(@backingInt(windows.Win32Error.NOT_ENOUGH_MEMORY));
    }

    var threads: [max_threads]std.Thread = undefined;
    var spawned: usize = 0;
    defer for (threads[0..spawned]) |t| t.join();
    while (spawned + 1 < n_threads) : (spawned += 1) {
        const b: *align(8) [scan_buf_size]u8 = @alignCast(bufs[(spawned + 1) * scan_buf_size ..][0..scan_buf_size]);
        threads[spawned] = std.Thread.spawn(.{ .stack_size = 128 * 1024 }, Ctx.worker, .{ &ctx, b }) catch break;
    }
    ctx.jobDone(); // 调用线程的“入队”这一份
    ctx.worker(bufs[0..scan_buf_size]);
}

const max_threads = 16;
const scan_buf_size = 64 * 1024;
/// 一个批次最多多少个文件：太大则并行度不够，太小则任务开销占比高。
const batch_max = 32;
const attr_dir: u32 = 0x10;
const attr_reparse: u32 = 0x400;

/// `\??\C:\x` → `\\?\C:\x`（就地改第二个字符）。传入的切片后面必须紧跟 0。
fn win32Form(nt_z: [:0]u16) [*:0]const u16 {
    nt_z[1] = '\\';
    return nt_z.ptr;
}

fn joinZ(buf: *[core.path.max_len + 1]u16, dir: []const u16, name: []const u16) ?[:0]u16 {
    const p = core.path.join(buf[0..core.path.max_len], dir, name) catch return null;
    buf[p.len] = 0;
    return buf[0..p.len :0];
}

/// 一组文件名，打包在一块 u16 里，以 0 分隔。
const Batch = struct {
    names: std.ArrayList(u16) = .empty,
    count: u32 = 0,

    fn add(b: *Batch, gpa: std.mem.Allocator, name: []const u16) !void {
        try b.names.ensureUnusedCapacity(gpa, name.len + 1);
        b.names.appendSliceAssumeCapacity(name);
        b.names.appendAssumeCapacity(0);
        b.count += 1;
    }
};

const Job = struct {
    kind: enum { dir, files, one },
    /// NT 路径。dir：要复制的源目录本身；files：这些文件所在的源目录。
    src: []u16,
    /// NT 路径。dir：要创建的目标目录；files：目标目录；one：源和目标都是文件本身的完整路径。
    dst: []u16,
    /// files：以 0 分隔的文件名。
    names: []u16 = &.{},

    fn free(j: Job, gpa: std.mem.Allocator) void {
        gpa.free(j.src);
        gpa.free(j.dst);
        gpa.free(j.names);
    }
};

const Ctx = struct {
    gpa: std.mem.Allocator,
    opts: Options,
    stats: *Stats,
    lock: win32.SRWLOCK = .{},
    cond: win32.CONDITION_VARIABLE = .{},
    jobs: std.ArrayList(Job) = .empty,
    /// 未完成的任务数 + 1（调用线程入队阶段）。归零即全部完成。
    pending: std.atomic.Value(u32) = .init(1),
    done: bool = false,

    fn canceled(c: *const Ctx) bool {
        const f = c.opts.cancel orelse return false;
        return f.load(.monotonic) != 0;
    }

    fn push(c: *Ctx, job: Job) !void {
        _ = c.pending.fetchAdd(1, .monotonic);
        win32.AcquireSRWLockExclusive(&c.lock);
        defer win32.ReleaseSRWLockExclusive(&c.lock);
        c.jobs.append(c.gpa, job) catch |e| {
            _ = c.pending.fetchSub(1, .monotonic);
            return e;
        };
        win32.WakeConditionVariable(&c.cond);
    }

    fn pushDir(c: *Ctx, src_parent: []const u16, dst_parent: []const u16, name: []const u16) !void {
        return c.pushDirAs(src_parent, dst_parent, name, name);
    }

    fn pushDirAs(c: *Ctx, src_parent: []const u16, dst_parent: []const u16, name: []const u16, dst_name: []const u16) !void {
        const src = try std.mem.concat(c.gpa, u16, &.{ src_parent, sep(src_parent), name });
        errdefer c.gpa.free(src);
        const dst = try std.mem.concat(c.gpa, u16, &.{ dst_parent, sep(dst_parent), dst_name });
        errdefer c.gpa.free(dst);
        try c.push(.{ .kind = .dir, .src = src, .dst = dst });
    }

    /// 单个改了名的文件（“保留两者”）。
    fn pushOne(c: *Ctx, src_parent: []const u16, dst_parent: []const u16, name: []const u16, dst_name: []const u16) !void {
        const src = try std.mem.concat(c.gpa, u16, &.{ src_parent, sep(src_parent), name });
        errdefer c.gpa.free(src);
        const dst = try std.mem.concat(c.gpa, u16, &.{ dst_parent, sep(dst_parent), dst_name });
        errdefer c.gpa.free(dst);
        try c.push(.{ .kind = .one, .src = src, .dst = dst });
    }

    fn paused(c: *const Ctx) bool {
        const f = c.opts.pause orelse return false;
        return f.load(.monotonic) != 0;
    }

    /// 暂停着就等（取消了马上返回）。
    fn waitWhilePaused(c: *const Ctx) void {
        while (c.paused() and !c.canceled()) win32.Sleep(50);
    }

    /// 把批次交出去（成功后 `b` 被清空，可以继续装下一批）。
    fn pushFiles(c: *Ctx, src_dir: []const u16, dst_dir: []const u16, b: *Batch) !void {
        const src = try c.gpa.dupe(u16, src_dir);
        errdefer c.gpa.free(src);
        const dst = try c.gpa.dupe(u16, dst_dir);
        errdefer c.gpa.free(dst);
        const names = try c.gpa.dupe(u16, b.names.items);
        errdefer c.gpa.free(names);
        try c.push(.{ .kind = .files, .src = src, .dst = dst, .names = names });
        b.names.clearRetainingCapacity();
        b.count = 0;
    }

    fn jobDone(c: *Ctx) void {
        if (c.pending.fetchSub(1, .acq_rel) != 1) return;
        win32.AcquireSRWLockExclusive(&c.lock);
        c.done = true;
        win32.ReleaseSRWLockExclusive(&c.lock);
        win32.WakeAllConditionVariable(&c.cond);
    }

    fn worker(c: *Ctx, buf: *align(8) [scan_buf_size]u8) void {
        while (true) {
            win32.AcquireSRWLockExclusive(&c.lock);
            while (c.jobs.items.len == 0 and !c.done) {
                _ = win32.SleepConditionVariableSRW(&c.cond, &c.lock, win32.INFINITE, 0);
            }
            const job = c.jobs.pop() orelse {
                win32.ReleaseSRWLockExclusive(&c.lock);
                return;
            };
            win32.ReleaseSRWLockExclusive(&c.lock);
            defer c.jobDone();
            defer job.free(c.gpa);
            if (c.canceled()) continue;
            c.waitWhilePaused();
            switch (job.kind) {
                .dir => c.copyDir(job.src, job.dst, buf),
                .files => c.copyFiles(job.src, job.dst, job.names),
                .one => {
                    var a: [core.path.max_len + 1]u16 = undefined;
                    var b: [core.path.max_len + 1]u16 = undefined;
                    if (job.src.len > core.path.max_len or job.dst.len > core.path.max_len) {
                        c.stats.fail(@backingInt(windows.Win32Error.FILENAME_EXCED_RANGE));
                        continue;
                    }
                    @memcpy(a[0..job.src.len], job.src);
                    a[job.src.len] = 0;
                    @memcpy(b[0..job.dst.len], job.dst);
                    b[job.dst.len] = 0;
                    c.copyOne(a[0..job.src.len :0], b[0..job.dst.len :0]);
                },
            }
        }
    }

    fn copyFiles(c: *Ctx, src_dir: []const u16, dst_dir: []const u16, packed_names: []const u16) void {
        var a: [core.path.max_len + 1]u16 = undefined;
        var b: [core.path.max_len + 1]u16 = undefined;
        var it = std.mem.splitScalar(u16, packed_names, 0);
        while (it.next()) |name| {
            if (name.len == 0) continue;
            c.waitWhilePaused();
            if (c.canceled()) return;
            const s = joinZ(&a, src_dir, name) orelse {
                c.stats.fail(@backingInt(windows.Win32Error.FILENAME_EXCED_RANGE));
                continue;
            };
            const d = joinZ(&b, dst_dir, name) orelse {
                c.stats.fail(@backingInt(windows.Win32Error.FILENAME_EXCED_RANGE));
                continue;
            };
            c.copyOne(s, d);
        }
    }

    fn copyOne(c: *Ctx, src: [:0]u16, dst: [:0]u16) void {
        const sz = win32Form(src);
        const dz = win32Form(dst);
        // 先按普通文件复制；如果源是链接，属性里有 REPARSE_POINT，下面再按链接复制。
        const attrs = win32.GetFileAttributesW(sz);
        var flags = c.opts.copy_flags;
        if (c.opts.exists != .overwrite) flags |= win32.COPY_FILE_FAIL_IF_EXISTS;
        var is_link = false;
        if (attrs != win32.INVALID_FILE_ATTRIBUTES and attrs & attr_reparse != 0) {
            is_link = true;
            flags |= win32.COPY_FILE_COPY_SYMLINK;
            if (attrs & attr_dir != 0) flags |= win32.COPY_FILE_DIRECTORY | win32.COPY_FILE_OPEN_AND_COPY_REPARSE_POINT;
        }
        var prog: Progress = .{ .c = c };
        const track = c.opts.track_bytes or c.opts.pause != null or c.opts.cancel != null;
        const params: win32.COPYFILE2_EXTENDED_PARAMETERS = .{
            .dwCopyFlags = flags,
            .pProgressRoutine = if (track) &Progress.routine else null,
            .pvCallbackContext = if (track) &prog else null,
        };
        var hr = win32.CopyFile2(sz, dz, &params);
        if (hr < 0 and c.opts.exists == .overwrite and hrToWin32(hr) == @backingInt(windows.Win32Error.ACCESS_DENIED)) {
            // 目标是只读 / 隐藏 / 系统文件：CopyFile2 不肯覆盖，去掉这几个属性再试一次（资源管理器替换时也这样）
            const da = win32.GetFileAttributesW(dz);
            const sticky: u32 = 0x1 | 0x2 | 0x4; // READONLY | HIDDEN | SYSTEM
            if (da != win32.INVALID_FILE_ATTRIBUTES and da & attr_dir == 0 and da & sticky != 0 and
                win32.SetFileAttributesW(dz, da & ~sticky).toBool())
            {
                c.stats.unadd(&prog);
                prog = .{ .c = c };
                hr = win32.CopyFile2(sz, dz, &params);
            }
        }
        if (hr >= 0) {
            _ = (if (is_link) &c.stats.links else &c.stats.files).fetchAdd(1, .monotonic);
        } else {
            const code = hrToWin32(hr);
            c.stats.unadd(&prog); // 没复制成的部分不算进进度
            const exists = code == @backingInt(windows.Win32Error.FILE_EXISTS) or code == @backingInt(windows.Win32Error.ALREADY_EXISTS);
            if (exists and c.opts.exists == .skip) {
                _ = c.stats.skipped.fetchAdd(1, .monotonic);
            } else if (code == @backingInt(windows.Win32Error.REQUEST_ABORTED) and c.canceled()) {
                // 取消：不算失败
            } else {
                c.stats.fail(code);
            }
        }
    }

    fn copyDir(c: *Ctx, src: []u16, dst: []u16, buf: *align(8) [scan_buf_size]u8) void {
        var a: [core.path.max_len + 1]u16 = undefined;
        var b: [core.path.max_len + 1]u16 = undefined;
        if (src.len > core.path.max_len or dst.len > core.path.max_len) return c.stats.fail(@backingInt(windows.Win32Error.FILENAME_EXCED_RANGE));
        @memcpy(a[0..src.len], src);
        a[src.len] = 0;
        @memcpy(b[0..dst.len], dst);
        b[dst.len] = 0;
        // CreateDirectoryExW 以源目录为模板：属性位（隐藏、压缩等）和备用数据流一起带过去
        if (!win32.CreateDirectoryExW(win32Form(a[0..src.len :0]), win32Form(b[0..dst.len :0]), null).toBool()) {
            const err = windows.GetLastError();
            if (err != .ALREADY_EXISTS or !c.opts.merge_existing_dirs) return c.stats.fail(@backingInt(err));
        } else {
            _ = c.stats.dirs.fetchAdd(1, .monotonic);
        }

        const h = switch (nt.open(null, src, .{
            .SPECIFIC = .{ .FILE_DIRECTORY = .{ .LIST = true, .TRAVERSE = true } },
        }, .OPEN, .{ .dir = true, .no_follow = true, .backup = true }, .{})) {
            .ok => |h| h,
            .err => |rc| return c.stats.fail(win32.RtlNtStatusToDosError(rc)),
        };
        defer nt.close(h);

        var batch: Batch = .{};
        defer batch.names.deinit(c.gpa);
        var iosb: windows.IO_STATUS_BLOCK = undefined;
        var restart = true;
        scan: while (!c.canceled()) {
            const rc = ntdll.NtQueryDirectoryFile(h, null, null, null, &iosb, buf, scan_buf_size, core.dirinfo.info_class, .FALSE, null, .fromBool(restart));
            restart = false;
            switch (rc) {
                .SUCCESS => {},
                .NO_MORE_FILES => break,
                else => {
                    c.stats.fail(win32.RtlNtStatusToDosError(rc));
                    break;
                },
            }
            if (iosb.Information == 0) break;
            var it: core.dirinfo.Iterator = .init(buf[0..iosb.Information]);
            while (it.next() catch {
                c.stats.fail(@backingInt(windows.Win32Error.FILE_CORRUPT));
                break :scan;
            }) |e| {
                var name_buf: [256]u16 = undefined;
                if (e.name.len > name_buf.len) {
                    c.stats.fail(@backingInt(windows.Win32Error.FILENAME_EXCED_RANGE));
                    continue;
                }
                const name = name_buf[0..e.name.len];
                for (name, e.name) |*d, s| d.* = s;
                if (e.attrs.DIRECTORY and !e.attrs.REPARSE_POINT) {
                    c.pushDir(src, dst, name) catch c.stats.fail(@backingInt(windows.Win32Error.NOT_ENOUGH_MEMORY));
                } else {
                    batch.add(c.gpa, name) catch {
                        c.stats.fail(@backingInt(windows.Win32Error.NOT_ENOUGH_MEMORY));
                        continue;
                    };
                    if (batch.count >= batch_max) {
                        // 满一批就交给别的线程；如果入队失败就自己当场复制
                        c.pushFiles(src, dst, &batch) catch {
                            c.copyFiles(src, dst, batch.names.items);
                            batch.names.clearRetainingCapacity();
                            batch.count = 0;
                        };
                    }
                }
            }
        }
        // 最后不满一批的文件自己复制，省一次入队
        if (batch.count > 0) c.copyFiles(src, dst, batch.names.items);
    }
};

/// CopyFile2 进度回调的上下文：记住这个文件已经算进 `Stats.bytes` 的字节数，按差值累加。
const Progress = struct {
    c: *Ctx,
    counted: u64 = 0,

    /// winbase.h 的 COPYFILE2_MESSAGE，只用到“块完成”这一种（Info 联合体从偏移 8 开始）。
    const Message = extern struct {
        type: u32,
        padding: u32,
        stream_number: u32,
        flags: u32,
        source: ?*anyopaque,
        destination: ?*anyopaque,
        chunk_number: u64,
        chunk_size: u64,
        stream_size: u64,
        stream_bytes: u64,
        total_file_size: u64,
        total_bytes: u64,
    };
    const CHUNK_FINISHED = 2; // COPYFILE2_CALLBACK_CHUNK_FINISHED
    const CONTINUE = 0; // COPYFILE2_PROGRESS_CONTINUE
    const CANCEL = 1; // COPYFILE2_PROGRESS_CANCEL

    fn routine(m: *const Message, ctx: ?*anyopaque) callconv(.winapi) u32 {
        const p: *Progress = @ptrCast(@alignCast(ctx.?));
        if (m.type == CHUNK_FINISHED and m.total_bytes > p.counted) {
            _ = p.c.stats.bytes.fetchAdd(m.total_bytes - p.counted, .monotonic);
            p.counted = m.total_bytes;
        }
        // 暂停：停在这一块之后，直到继续或取消
        p.c.waitWhilePaused();
        return if (p.c.canceled()) CANCEL else CONTINUE;
    }

    comptime {
        if (@sizeOf(usize) == 8) std.debug.assert(@offsetOf(Message, "total_bytes") == 72);
    }
};

fn sep(dir: []const u16) []const u16 {
    return if (dir.len > 0 and dir[dir.len - 1] == '\\') &.{} else &.{'\\'};
}

/// HRESULT_FROM_WIN32 的逆运算；不是 Win32 设施的 HRESULT 原样返回。
pub fn hrToWin32(hr: i32) u32 {
    const u: u32 = @bitCast(hr);
    return if (u & 0xFFFF0000 == 0x80070000) u & 0xFFFF else u;
}
