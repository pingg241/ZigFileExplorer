//! 新建 7z（“压缩为 → 7z 文件”，Windows 11 23H2 起资源管理器也有）。
//!
//! 和新建 tar 一样先把树走一遍（zipcreate.collect），所有非空文件的内容按顺序首尾相接成一条“虚拟”的流，
//! 切成 `block` 大小的块；工作线程各取一块，就地读出这一块（带偏移的 ReadFile），压成一段从重置字典开始的
//! LZMA2（core/lzmaenc.zig），再按块的顺序写进输出文件。块之间互不依赖，所以压缩是并行的，
//! 解压的一方（7-Zip、我们自己的 core/sevenzip.zig）也能按这些重置点并行解。
//! 每个文件的 CRC32 在按顺序写的那一步顺手算（块里属于哪些文件是算得出来的）。
//! 全部写完再写头（core/sevenzipwrite.zig），最后回到开头写 32 字节的签名头。

const std = @import("std");
const windows = std.os.windows;
const core = @import("core");
const win32 = @import("win32.zig");
const nt = @import("nt.zig");
const zipcreate = @import("zipcreate.zig");

const lzmaenc = core.lzmaenc;
const szw = core.sevenzipwrite;
const Allocator = std.mem.Allocator;

pub const Options = struct {
    threads: usize = 4,
    lzma: lzmaenc.Options = .{},
    /// 每块多大（每块从空字典开始；块越小并行越好、压缩率越差一点）
    block: usize = 8 << 20,
};

pub const Stats = zipcreate.Stats;

/// 把 `srcs`（完整路径，文件或文件夹）压成 `dest`（不能已存在）。失败时删掉写了一半的文件。
pub fn create(gpa: Allocator, srcs: []const []const u16, dest: [:0]const u16, opts: Options, stats: *Stats) !void {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var items: std.ArrayList(zipcreate.Item) = .empty;
    try zipcreate.collect(gpa, arena, srcs, &items);

    // 有数据的条目在流里的起点；data[k] 是第 k 个有数据的条目在 items 里的下标
    var data: std.ArrayList(u32) = .empty;
    var offs: std.ArrayList(u64) = .empty;
    var total: u64 = 0;
    for (items.items, 0..) |it, i| {
        if (it.dir or it.size == 0) continue;
        try data.append(arena, @intCast(i));
        try offs.append(arena, total);
        total += it.size;
    }
    try offs.append(arena, total);

    const out = win32.CreateFileW(dest, win32.GENERIC_WRITE | 0x00010000, 0, null, win32.CREATE_NEW, win32.FILE_ATTRIBUTE_NORMAL, null); // | DELETE
    if (out == win32.INVALID_HANDLE_VALUE) return if (windows.GetLastError() == .FILE_EXISTS) error.PathAlreadyExists else error.AccessDenied;
    defer windows.CloseHandle(out);
    errdefer _ = nt.markDelete(out, .posix);

    const crcs = try arena.alloc(core.crc32.Crc32, data.items.len);
    for (crcs) |*c| c.* = .init();

    var ctx: Ctx = .{
        .gpa = gpa,
        .items = items.items,
        .data = data.items,
        .offs = offs.items,
        .total = total,
        .block = opts.block,
        .blocks = (total + opts.block - 1) / opts.block,
        .out = out,
        .opts = opts,
        .stats = stats,
        .crcs = crcs,
    };
    var packed_size: u64 = 0;
    if (total > 0) {
        const n = @max(1, @min(opts.threads, ctx.blocks, 16));
        var pool: [16]std.Thread = undefined;
        var spawned: usize = 0;
        while (spawned + 1 < n) : (spawned += 1) {
            pool[spawned] = std.Thread.spawn(.{ .stack_size = 1024 * 1024 }, Ctx.worker, .{&ctx}) catch break;
        }
        ctx.worker();
        for (pool[0..spawned]) |t| t.join();
        if (ctx.failed.load(.monotonic)) return ctx.err orelse error.WriteFailed;
        // LZMA2 流的结尾
        try zipcreate.pwrite(out, &.{0}, ctx.out_at);
        packed_size = ctx.out_at + 1 - 32;
    }

    // 头
    const entries = try arena.alloc(szw.Entry, items.items.len);
    var k: usize = 0;
    for (items.items, entries) |it, *e| {
        const name = std.mem.trimEnd(u8, it.name, "/");
        const name16 = try std.unicode.utf8ToUtf16LeAlloc(arena, name);
        var crc: u32 = 0;
        if (!it.dir and it.size > 0) {
            crc = crcs[k].final();
            k += 1;
        }
        e.* = .{ .name = name16, .dir = it.dir, .size = if (it.dir) 0 else it.size, .crc = crc, .mtime = @bitCast(it.mtime), .attrs = it.attrs };
    }
    var hdr: std.ArrayList(u8) = .empty;
    try szw.writeHeader(arena, &hdr, entries, packed_size, lzmaenc.dictProp(@min(@as(u64, 1) << opts.lzma.window_log, @max(total, 4096))));
    try zipcreate.pwrite(out, hdr.items, 32 + packed_size);
    const sig = szw.signatureHeader(packed_size, hdr.items);
    try zipcreate.pwrite(out, &sig, 0);
    _ = stats.bytes_out.fetchAdd(32 + hdr.items.len + @intFromBool(total > 0), .monotonic);
    for (items.items) |it| {
        if (it.dir) continue;
        _ = stats.files.fetchAdd(1, .monotonic);
        _ = stats.bytes_in.fetchAdd(it.size, .monotonic);
    }
}

const Ctx = struct {
    gpa: Allocator,
    items: []const zipcreate.Item,
    data: []const u32,
    /// 最后一个元素是流的总长
    offs: []const u64,
    total: u64,
    block: usize,
    blocks: u64,
    out: windows.HANDLE,
    opts: Options,
    stats: *Stats,
    crcs: []core.crc32.Crc32,
    take: std.atomic.Value(u64) = .init(0),
    failed: std.atomic.Value(bool) = .init(false),
    err: ?anyerror = null,
    /// 按块的顺序写：`written` 块已经写完，下一块写到 `out_at`（从签名头后面开始）
    lock: win32.SRWLOCK = .{},
    cond: win32.CONDITION_VARIABLE = .{},
    written: u64 = 0,
    out_at: u64 = 32,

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
        w.enc = lzmaenc.Encoder.init(c.gpa, c.opts.lzma) catch |e| return c.fail(e);
        while (!c.failed.load(.monotonic)) {
            const k = c.take.fetchAdd(1, .monotonic);
            if (k >= c.blocks) return;
            c.one(&w, k) catch |e| return c.fail(e);
        }
    }

    /// 第一个和 [start, …) 有交集的有数据条目（offs 里最后一个 <= start 的）。
    fn firstAt(c: *const Ctx, start: u64) usize {
        return std.sort.upperBound(u64, c.offs[0..c.data.len], start, struct {
            fn cmp(key: u64, v: u64) std.math.Order {
                return std.math.order(key, v);
            }
        }.cmp) -| 1;
    }

    fn one(c: *Ctx, w: *Worker, k: u64) !void {
        const s = k * c.block;
        const e = @min(c.total, s + c.block);
        const len: usize = @intCast(e - s);
        try w.raw.resize(c.gpa, len);
        const buf = w.raw.items;
        @memset(buf, 0);
        var i = c.firstAt(s);
        while (i < c.data.len and c.offs[i] < e) : (i += 1) {
            const d0 = c.offs[i];
            const d1 = c.offs[i + 1];
            const from = @max(d0, s);
            const to = @min(d1, e);
            if (to <= from) continue;
            w.read(c, c.data[i], from - d0, buf[@intCast(from - s)..@intCast(to - s)]);
        }
        w.packed_buf.clearRetainingCapacity();
        try w.packed_buf.ensureTotalCapacity(c.gpa, len / 2 + 4096);
        try w.enc.?.encodeBlock(c.gpa, buf, &w.packed_buf);

        // 按块的顺序：算 CRC、写出去
        win32.AcquireSRWLockExclusive(&c.lock);
        defer win32.ReleaseSRWLockExclusive(&c.lock);
        while (c.written != k and !c.failed.load(.monotonic)) _ = win32.SleepConditionVariableSRW(&c.cond, &c.lock, win32.INFINITE, 0);
        if (c.failed.load(.monotonic)) return;
        i = c.firstAt(s);
        while (i < c.data.len and c.offs[i] < e) : (i += 1) {
            const from = @max(c.offs[i], s);
            const to = @min(c.offs[i + 1], e);
            if (to <= from) continue;
            c.crcs[i].update(buf[@intCast(from - s)..@intCast(to - s)]);
        }
        try zipcreate.pwrite(c.out, w.packed_buf.items, c.out_at);
        c.out_at += w.packed_buf.items.len;
        c.written += 1;
        _ = c.stats.bytes_out.fetchAdd(w.packed_buf.items.len, .monotonic);
        win32.WakeAllConditionVariable(&c.cond);
    }
};

/// 每个线程一份。
const Worker = struct {
    raw: std.ArrayList(u8) = .empty,
    packed_buf: std.ArrayList(u8) = .empty,
    enc: ?lzmaenc.Encoder = null,
    file: ?windows.HANDLE = null,
    file_idx: usize = 0,

    fn deinit(w: *Worker, gpa: Allocator) void {
        if (w.file) |h| windows.CloseHandle(h);
        w.raw.deinit(gpa);
        w.packed_buf.deinit(gpa);
        if (w.enc) |*e| e.deinit(gpa);
    }

    /// 读第 `i` 个条目从 `off` 起的 `dst.len` 字节；打不开或读到的比预期短（文件变小了）就留着 0 并记一次失败。
    fn read(w: *Worker, c: *Ctx, i: usize, off: u64, dst: []u8) void {
        const it = c.items[i];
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
