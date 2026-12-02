//! 新建 tar / tar.gz（“压缩为 → TAR 文件 / TAR.GZ 文件”）。
//!
//! 先把要打包的树走一遍（和新建 zip 共用 zipcreate.collect），每个条目的头长度、数据长度都是事先知道的，
//! 所以整个 tar 的字节流是“虚拟”的：第 k 段 [k × seg, (k+1) × seg) 由哪些头、哪些文件的哪一截组成
//! 直接算得出来。工作线程各取一段，就地拼出这一段（头现做，文件数据用带偏移的 ReadFile 读）：
//!   * .tar：这一段在输出文件里的位置就是它在流里的位置，带偏移的 WriteFile 直接写，线程之间不用排队；
//!   * .tar.gz：每段压成一个独立的 gzip 成员（各自从空字典开始），按段的顺序接在一起写。
//!     多个 gzip 成员首尾相接仍然是一个合法的 gzip 文件（RFC 1952 第 2.2 节），gzip、tar.exe、7-Zip
//!     都按一个流解开；代价是每段开头没有前一段的字典，压缩率略差一点（段是 1 MiB，差得很少）。
//! 头格式见 core/tar.zig（中文名写进 PAX 的 path，tar.exe 和资源管理器都认）。

const std = @import("std");
const windows = std.os.windows;
const core = @import("core");
const win32 = @import("win32.zig");
const nt = @import("nt.zig");
const zipcreate = @import("zipcreate.zig");

const tar = core.tar;
const flate = std.compress.flate;
const Allocator = std.mem.Allocator;

pub const Format = enum { tar, tar_gz };

pub const Options = struct {
    format: Format = .tar_gz,
    threads: usize = 4,
    level: flate.Compress.Options = .default,
};

/// 和新建 zip 一样的计数（files / bytes_in / bytes_out / failed）；failed 是打不开或读的时候变短了的文件
/// （变短的部分补 0，条目还在）。
pub const Stats = zipcreate.Stats;

/// 每段多大（tar.gz 的一个 gzip 成员）。
const seg_gz: u64 = 1 << 20;
const seg_tar: u64 = 4 << 20;

/// 把 `srcs`（完整路径，文件或文件夹）打包成 `dest`（不能已存在）。失败时删掉写了一半的文件。
pub fn create(gpa: Allocator, srcs: []const []const u16, dest: [:0]const u16, opts: Options, stats: *Stats) !void {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var items: std.ArrayList(zipcreate.Item) = .empty;
    try zipcreate.collect(gpa, arena, srcs, &items);

    // 每个条目在 tar 流里的起点；最后一个元素是结尾两个空块的起点
    const offs = try arena.alloc(u64, items.items.len + 1);
    var at: u64 = 0;
    for (items.items, 0..) |it, i| {
        offs[i] = at;
        at += tar.headerLen(it.name, it.size) + (if (it.dir) 0 else tar.paddedSize(it.size));
    }
    offs[items.items.len] = at;
    const total = at + 2 * tar.block;

    const out = win32.CreateFileW(dest, win32.GENERIC_WRITE | 0x00010000, 0, null, win32.CREATE_NEW, win32.FILE_ATTRIBUTE_NORMAL, null); // | DELETE
    if (out == win32.INVALID_HANDLE_VALUE) return if (windows.GetLastError() == .FILE_EXISTS) error.PathAlreadyExists else error.AccessDenied;
    defer windows.CloseHandle(out);
    errdefer _ = nt.markDelete(out, .posix);

    const seg = if (opts.format == .tar) seg_tar else seg_gz;
    var ctx: Ctx = .{
        .gpa = gpa,
        .items = items.items,
        .offs = offs,
        .total = total,
        .seg = seg,
        .segs = (total + seg - 1) / seg,
        .out = out,
        .opts = opts,
        .stats = stats,
    };
    const n = @max(1, @min(opts.threads, ctx.segs));
    var pool: [32]std.Thread = undefined;
    var spawned: usize = 0;
    while (spawned + 1 < @min(n, pool.len)) : (spawned += 1) {
        pool[spawned] = std.Thread.spawn(.{ .stack_size = 1024 * 1024 }, Ctx.worker, .{&ctx}) catch break;
    }
    ctx.worker();
    for (pool[0..spawned]) |t| t.join();
    if (ctx.failed.load(.monotonic)) return ctx.err orelse error.WriteFailed;
    for (items.items) |it| {
        if (it.dir) continue;
        _ = stats.files.fetchAdd(1, .monotonic);
        _ = stats.bytes_in.fetchAdd(it.size, .monotonic);
    }
}

const Ctx = struct {
    gpa: Allocator,
    items: []const zipcreate.Item,
    offs: []const u64,
    total: u64,
    seg: u64,
    segs: u64,
    out: windows.HANDLE,
    opts: Options,
    stats: *Stats,
    take: std.atomic.Value(u64) = .init(0),
    failed: std.atomic.Value(bool) = .init(false),
    err: ?anyerror = null,
    /// tar.gz：按顺序写，`written` 段已经写完，下一段写到 `out_at`
    lock: win32.SRWLOCK = .{},
    cond: win32.CONDITION_VARIABLE = .{},
    written: u64 = 0,
    out_at: u64 = 0,

    fn fail(c: *Ctx, e: anyerror) void {
        win32.AcquireSRWLockExclusive(&c.lock);
        defer win32.ReleaseSRWLockExclusive(&c.lock);
        if (c.err == null) c.err = e;
        c.failed.store(true, .monotonic);
        win32.WakeAllConditionVariable(&c.cond);
    }

    fn worker(c: *Ctx) void {
        var w: Worker = .{};
        defer w.deinit(c.gpa);
        while (!c.failed.load(.monotonic)) {
            const k = c.take.fetchAdd(1, .monotonic);
            if (k >= c.segs) return;
            c.one(&w, k) catch |e| return c.fail(e);
        }
    }

    fn one(c: *Ctx, w: *Worker, k: u64) !void {
        const s = k * c.seg;
        const e = @min(c.total, s + c.seg);
        const len: usize = @intCast(e - s);
        try w.raw.resize(c.gpa, len);
        try c.fill(w, w.raw.items, s);
        switch (c.opts.format) {
            .tar => {
                try zipcreate.pwrite(c.out, w.raw.items, s);
                _ = c.stats.bytes_out.fetchAdd(len, .monotonic);
            },
            .tar_gz => {
                if (w.window.len == 0) w.window = try c.gpa.alloc(u8, flate.max_window_len);
                w.gz.clearRetainingCapacity();
                var aw: std.Io.Writer.Allocating = .fromArrayList(c.gpa, &w.gz);
                // Compress.init 断言输出的缓冲区比 8 字节大（第一段时 gz 还是空的）；顺便按压一半预留
                aw.ensureUnusedCapacity(len / 2 + 4096) catch {
                    w.gz = aw.toArrayList();
                    return error.OutOfMemory;
                };
                const r = gzipMember(&w.c, w.window, w.raw.items, &aw.writer, c.opts.level);
                w.gz = aw.toArrayList();
                r catch return error.OutOfMemory;
                // 按段的顺序写
                win32.AcquireSRWLockExclusive(&c.lock);
                defer win32.ReleaseSRWLockExclusive(&c.lock);
                while (c.written != k and !c.failed.load(.monotonic)) _ = win32.SleepConditionVariableSRW(&c.cond, &c.lock, win32.INFINITE, 0);
                if (c.failed.load(.monotonic)) return;
                try zipcreate.pwrite(c.out, w.gz.items, c.out_at);
                c.out_at += w.gz.items.len;
                c.written += 1;
                _ = c.stats.bytes_out.fetchAdd(w.gz.items.len, .monotonic);
                win32.WakeAllConditionVariable(&c.cond);
            },
        }
    }

    /// 拼出流里从 `start` 开始的 `buf.len` 个字节。
    fn fill(c: *Ctx, w: *Worker, buf: []u8, start: u64) !void {
        @memset(buf, 0); // 补齐用的 0 和结尾的两个空块
        const end = start + buf.len;
        // 第一个和这一段有交集的条目：offs 里最后一个 <= start 的
        var i = std.sort.upperBound(u64, c.offs[0..c.items.len], start, struct {
            fn cmp(key: u64, v: u64) std.math.Order {
                return std.math.order(key, v);
            }
        }.cmp) -| 1;
        while (i < c.items.len and c.offs[i] < end) : (i += 1) {
            const it = c.items[i];
            const entry: tar.NewEntry = .{
                .name = it.name,
                .size = if (it.dir) 0 else it.size,
                .mtime = tar.filetimeToUnix(it.mtime),
                .mode = if (it.dir) 0o755 else if (it.attrs & 1 != 0) 0o444 else 0o644, // FILE_ATTRIBUTE_READONLY
                .dir = it.dir,
            };
            const h0 = c.offs[i];
            const hlen = tar.headerLen(it.name, entry.size);
            // 头
            if (h0 + hlen > start and h0 < end) {
                try w.hdr.resize(c.gpa, hlen);
                const h = tar.writeHeader(w.hdr.items, entry);
                copyOverlap(buf, start, h, h0);
            }
            // 数据
            if (it.dir or it.size == 0) continue;
            const d0 = h0 + hlen;
            const d1 = d0 + it.size;
            if (d1 <= start or d0 >= end) continue;
            const from = @max(d0, start);
            const to = @min(d1, end);
            w.read(c, i, it, from - d0, buf[@intCast(from - start)..@intCast(to - start)]);
        }
    }
};

/// 把 `src` 压成一个完整的 gzip 成员（头、deflate 数据、CRC32 和长度）。
fn gzipMember(c: *flate.Compress, window: []u8, src: []const u8, out: *std.Io.Writer, level: flate.Compress.Options) std.Io.Writer.Error!void {
    c.* = try flate.Compress.init(out, window, .gzip, level);
    try c.writer.writeAll(src);
    try c.finish();
}

/// 把放在流里 `src_at` 处的 `src` 和缓冲区（流里 `dst_at` 起）重叠的部分复制过去。
fn copyOverlap(dst: []u8, dst_at: u64, src: []const u8, src_at: u64) void {
    const lo = @max(dst_at, src_at);
    const hi = @min(dst_at + dst.len, src_at + src.len);
    if (hi <= lo) return;
    @memcpy(dst[@intCast(lo - dst_at)..@intCast(hi - dst_at)], src[@intCast(lo - src_at)..@intCast(hi - src_at)]);
}

/// 每个线程一份。
const Worker = struct {
    raw: std.ArrayList(u8) = .empty,
    gz: std.ArrayList(u8) = .empty,
    hdr: std.ArrayList(u8) = .empty,
    c: flate.Compress = undefined,
    window: []u8 = &.{},
    /// 正开着的文件（连着几段都在读同一个大文件时不用重开）
    file: ?windows.HANDLE = null,
    file_idx: usize = 0,

    fn deinit(w: *Worker, gpa: Allocator) void {
        if (w.file) |h| windows.CloseHandle(h);
        w.raw.deinit(gpa);
        w.gz.deinit(gpa);
        w.hdr.deinit(gpa);
        if (w.window.len > 0) gpa.free(w.window);
    }

    /// 读第 `i` 个条目从 `off` 起的 `dst.len` 字节；打不开或读到的比预期短（文件变小了）就留着 0 并记一次失败。
    fn read(w: *Worker, c: *Ctx, i: usize, it: zipcreate.Item, off: u64, dst: []u8) void {
        if (w.file == null or w.file_idx != i) {
            if (w.file) |h| windows.CloseHandle(h);
            w.file = null;
            const h = win32.CreateFileW(it.path, win32.GENERIC_READ, win32.FILE_SHARE_ALL, null, win32.OPEN_EXISTING, 0x08000000, null); // FILE_FLAG_SEQUENTIAL_SCAN
            if (h == win32.INVALID_HANDLE_VALUE) {
                if (off == 0) _ = c.stats.failed.fetchAdd(1, .monotonic);
                return;
            }
            w.file = h;
            w.file_idx = i;
        }
        var got_total: usize = 0;
        while (got_total < dst.len) {
            const at = off + got_total;
            var ov: win32.OVERLAPPED = .{ .Offset = @truncate(at), .OffsetHigh = @truncate(at >> 32) };
            var got: u32 = 0;
            const want: u32 = @intCast(@min(dst.len - got_total, 1 << 30));
            if (!win32.ReadFile(w.file.?, dst[got_total..].ptr, want, &got, &ov).toBool() or got == 0) {
                _ = c.stats.failed.fetchAdd(1, .monotonic);
                return;
            }
            got_total += got;
        }
    }
};
