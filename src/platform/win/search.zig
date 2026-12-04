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
//!
//! 以管理员运行时还有第二条路（`runIndexed`）：本地 NTFS 卷的整卷文件名索引（mft.zig，读 MFT 建立、
//! 之后跟着 USN 日志更新）。搜索根在索引里，就直接在内存里多线程匹配，不碰磁盘；命中的条目再并行
//! 查一次大小和修改时间。索引不可用（非管理员、不是本地 NTFS、日志读不了）时退回上面的枚举。

const std = @import("std");
const windows = std.os.windows;
const ntdll = windows.ntdll;
const core = @import("core");
const win32 = @import("win32.zig");
const nt = @import("nt.zig");
const mft = @import("mft.zig");
const contentsearch = @import("contentsearch.zig");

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
    /// 结果来自卷索引（没有逐个文件夹枚举）
    indexed: std.atomic.Value(bool) = .init(false),
    /// 全盘搜索：每个名字前面接上盘符（"C:\\"），名字就成了完整路径。一个盘搜完才换下一个
    prefix: [3]u16 = undefined,
    prefix_len: u8 = 0,

    fn merge(s: *Sink, gpa: std.mem.Allocator, local: *core.entries.List) void {
        if (local.len() == 0) return;
        const items = local.items.slice();
        win32.AcquireSRWLockExclusive(&s.lock);
        var full: [core.path.max_len]u16 = undefined;
        for (0..local.len()) |i| {
            var name = local.name(@intCast(i));
            if (s.prefix_len > 0) {
                const pl = s.prefix_len;
                if (name.len + pl > full.len) continue;
                @memcpy(full[0..pl], s.prefix[0..pl]);
                @memcpy(full[pl..][0..name.len], name);
                name = full[0 .. pl + name.len];
            }
            s.batch.append(gpa, name, .{
                .attrs = items.items(.attrs)[i],
                .size = items.items(.size)[i],
                .mtime = items.items(.mtime)[i],
                .ctime = items.items(.ctime)[i],
                .atime = items.items(.atime)[i],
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
    /// content: 筛选（没有时为 null）
    needles: ?*const core.contentmatch.Needles = null,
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

    fn worker(c: *Ctx, buf: *align(8) [scan_buf_size]u8, rbuf: []u8) void {
        defer contentsearch.threadDone();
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

            c.runJob(job, buf, rbuf, &local);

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

    fn runJob(c: *Ctx, job: Job, buf: *align(8) [scan_buf_size]u8, rbuf: []u8, local: *core.entries.List) void {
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
                var hit = c.matcher.matchesEntry(e.name, e.attrs.DIRECTORY, e.size, e.mtime);
                if (hit) if (c.needles) |nd| {
                    // 名字和其余条件都对上了才读内容
                    hit = !contentsearch.skip(e.name, e.size) and contentsearch.fileContains(h, e.name, nd, rbuf);
                };
                if (!descend and !hit) continue;
                const rel = joinRel(c.gpa, node.rel, e.name) catch continue;
                if (hit) {
                    local.append(c.gpa, rel, .{ .attrs = e.attrs, .size = e.size, .mtime = e.mtime, .ctime = e.ctime, .atime = e.atime, .reparse_tag = e.reparse_tag }) catch {};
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

    var nd: core.contentmatch.Needles = undefined;
    const want_content = matcher.filter.content.len > 0;
    if (want_content) nd = contentsearch.needles(matcher.filter.content);
    const rbufs = try gpa.alloc(u8, if (want_content) n_threads * contentsearch.buf_size else 0);
    defer gpa.free(rbufs);
    const rsz: usize = if (want_content) contentsearch.buf_size else 0;

    var ctx: Ctx = .{ .gpa = gpa, .root_nt = root_nt, .matcher = matcher, .sink = sink, .cancel = cancel, .needles = if (want_content) &nd else null };
    defer ctx.jobs.deinit(gpa);
    try ctx.push(.{ .parent = null, .rel = try gpa.alloc(u16, 0) });

    var threads_buf: [max_threads]std.Thread = undefined;
    var spawned: usize = 0;
    defer for (threads_buf[0..spawned]) |t| t.join();
    while (spawned + 1 < n_threads) : (spawned += 1) {
        const b: *align(8) [scan_buf_size]u8 = @alignCast(bufs[(spawned + 1) * scan_buf_size ..][0..scan_buf_size]);
        threads_buf[spawned] = std.Thread.spawn(.{ .stack_size = stackFor(want_content) }, Ctx.worker, .{ &ctx, b, rbufs[(spawned + 1) * rsz ..][0..rsz] }) catch break;
    }
    ctx.worker(bufs[0..scan_buf_size], rbufs[0..rsz]);
}

// ---------------------------------------------------------------- 用卷索引搜

/// FILE_NETWORK_OPEN_INFORMATION（wdm.h）
const NetworkOpenInfo = extern struct {
    creation: i64,
    last_access: i64,
    last_write: i64,
    change: i64,
    allocation: i64,
    end_of_file: i64,
    attrs: u32,
};
comptime {
    std.debug.assert(@sizeOf(NetworkOpenInfo) == 56);
}
/// ZwQueryFullAttributesFile（ntifs.h，learn.microsoft.com 有文档）：按名字查属性、大小、时间，不用打开句柄。
extern "ntdll" fn NtQueryFullAttributesFile(*const windows.OBJECT.ATTRIBUTES, *NetworkOpenInfo) callconv(.winapi) windows.NTSTATUS;

const Found = struct {
    /// 相对搜索根的路径，首尾相接
    paths: std.ArrayList(u16) = .empty,
    ends: std.ArrayList(u32) = .empty,
    attrs: std.ArrayList(u32) = .empty,

    fn deinit(f: *Found, gpa: std.mem.Allocator) void {
        f.paths.deinit(gpa);
        f.ends.deinit(gpa);
        f.attrs.deinit(gpa);
    }
    fn path(f: *const Found, i: usize) []const u16 {
        const s: usize = if (i == 0) 0 else f.ends.items[i - 1];
        return f.paths.items[s..f.ends.items[i]];
    }
};

/// 搜索根所在卷有可用的索引就用它搜，返回 true；否则什么都不做返回 false（调用方去枚举）。
pub fn runIndexed(gpa: std.mem.Allocator, root_nt: []const u16, matcher: *const core.search.Matcher, sink: *Sink, cancel: Cancel) bool {
    // 只处理 \??\X:\...
    if (root_nt.len < 7 or !std.mem.eql(u16, root_nt[0..4], &[_]u16{ '\\', '?', '?', '\\' }) or root_nt[5] != ':' or root_nt[6] != '\\') return false;
    const vol = mft.volumeFor(root_nt[4]) orelse return false;
    {
        const jbuf = gpa.alignedAlloc(u8, .@"8", 64 * 1024) catch return false;
        defer gpa.free(jbuf);
        vol.sync(gpa, jbuf);
    }
    if (!vol.live) return false; // 日志读不了：索引会过时，不用
    // 搜索根的卷序列号和 MFT 记录号（一次调用都拿到）。不比较路径文本：%TEMP% 常带 8.3 短名
    const h = switch (nt.open(null, root_nt, .{ .SPECIFIC = .{ .FILE = .{ .READ_ATTRIBUTES = true } } }, .OPEN, .{ .dir = true, .backup = true }, .{})) {
        .ok => |hh| hh,
        .err => return false,
    };
    var bhfi: win32.BY_HANDLE_FILE_INFORMATION = undefined;
    const got = win32.GetFileInformationByHandle(h, &bhfi).toBool();
    nt.close(h);
    // 经过目录联接到了别的卷上
    if (!got or bhfi.volume_serial != vol.serial) return false;
    const root_record = core.index.record(@as(u64, bhfi.index_high) << 32 | bhfi.index_low);

    var found: Found = .{};
    defer found.deinit(gpa);
    {
        vol.lockShared();
        defer vol.unlockShared();
        const ix = &vol.ix;
        var buf: [core.path.max_len]u16 = undefined;
        // 索引里得有这个文件夹（刚建的文件夹上面 sync 过了，一般都在）
        if (root_record != core.index.root_record) {
            if (ix.indexOfRecord(root_record) == null) return false;
        }

        const hits = core.index.searchParallel(ix, gpa, matcher, root_record, std.math.maxInt(usize), 0) catch return false;
        defer gpa.free(hits);
        found.ends.ensureTotalCapacity(gpa, hits.len) catch return false;
        found.attrs.ensureTotalCapacity(gpa, hits.len) catch return false;
        for (hits) |i| {
            const p = ix.relPathUnder(&buf, i, root_record) orelse continue;
            found.paths.appendSlice(gpa, p) catch return false;
            found.ends.appendAssumeCapacity(@intCast(found.paths.items.len));
            found.attrs.appendAssumeCapacity(ix.attrsOf(i));
        }
    }
    sink.indexed.store(true, .monotonic);
    if (cancel.requested()) return true;

    // 大小和修改时间：索引里没有，按相对搜索根的名字并行查
    const root_h = switch (nt.open(null, root_nt, .{ .SPECIFIC = .{ .FILE_DIRECTORY = .{ .TRAVERSE = true } } }, .OPEN, .{ .dir = true, .backup = true }, .{})) {
        .ok => |hh| hh,
        .err => null,
    };
    defer if (root_h) |rh| nt.close(rh);
    const n = found.ends.items.len;
    const n_threads: usize = @max(1, @min(8, @min(std.Thread.getCpuCount() catch 1, (n + 511) / 512)));
    var nd: core.contentmatch.Needles = undefined;
    const want_content = matcher.filter.content.len > 0;
    if (want_content) nd = contentsearch.needles(matcher.filter.content);
    const Part = struct {
        fn run(gpa_: std.mem.Allocator, f: *const Found, root: ?HANDLE, m: *const core.search.Matcher, s: *Sink, c: Cancel, needles: ?*const core.contentmatch.Needles, from: usize, to: usize) void {
            defer contentsearch.threadDone();
            var local: core.entries.List = .{};
            const rbuf: []u8 = if (needles != null) (gpa_.alloc(u8, contentsearch.buf_size) catch return) else &.{};
            defer gpa_.free(rbuf);
            defer {
                s.merge(gpa_, &local);
                local.deinit(gpa_);
            }
            for (from..to) |i| {
                if (c.requested()) return;
                const p = f.path(i);
                var e: core.entries.List.NewEntry = .{ .attrs = @bitCast(f.attrs.items[i]), .size = 0, .mtime = 0 };
                if (root) |rh| {
                    var us = windows.UNICODE_STRING.init(p);
                    const oa: windows.OBJECT.ATTRIBUTES = .{ .RootDirectory = rh, .ObjectName = &us };
                    var info: NetworkOpenInfo = undefined;
                    if (NtQueryFullAttributesFile(&oa, &info) == .SUCCESS) {
                        e.attrs = @bitCast(info.attrs);
                        e.size = if (info.attrs & 0x10 != 0) 0 else @bitCast(info.end_of_file);
                        e.mtime = info.last_write;
                        e.ctime = info.creation;
                        e.atime = info.last_access;
                    } else if (f.attrs.items[i] & 0x10 == 0) {
                        continue; // 文件已经不在了（索引还没跟上删除）
                    }
                }
                // 大小 / 修改时间的筛选：索引里没有，查到了才能判断
                if (!m.filter.okMeta(e.attrs.DIRECTORY, e.size, e.mtime)) continue;
                if (needles) |ndl| {
                    if (root == null or contentsearch.skip(p, e.size) or !contentsearch.fileContains(root, p, ndl, rbuf)) continue;
                }
                local.append(gpa_, p, e) catch {};
                if (local.len() >= flush_every) s.merge(gpa_, &local);
            }
        }
    };
    var threads: [8]?std.Thread = @splat(null);
    const chunk = (n + n_threads - 1) / @max(1, n_threads);
    for (1..n_threads) |k| {
        const from = @min(n, k * chunk);
        const to = @min(n, (k + 1) * chunk);
        threads[k] = std.Thread.spawn(.{ .stack_size = stackFor(want_content) }, Part.run, .{ gpa, &found, root_h, matcher, sink, cancel, if (want_content) &nd else null, from, to }) catch blk: {
            Part.run(gpa, &found, root_h, matcher, sink, cancel, if (want_content) &nd else null, from, to);
            break :blk null;
        };
    }
    Part.run(gpa, &found, root_h, matcher, sink, cancel, if (want_content) &nd else null, 0, @min(n, chunk));
    for (threads) |th| if (th) |t| t.join();
    return true;
}

/// 搜索线程的栈：只看名字 128 KiB 够了；要读内容时 IFilter（第三方的 PDF 筛选器之类）栈用得多，给 2 MiB（只是保留，用到才提交）。
fn stackFor(content: bool) usize {
    return if (content) 2 * 1024 * 1024 else 128 * 1024;
}
