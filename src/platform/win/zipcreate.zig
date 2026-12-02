//! 新建 zip（“压缩为 ZIP 文件”）：多线程压缩，每个线程压一个文件，写到输出文件里各自预留好的位置。
//!
//! 资源管理器的“发送到 → 压缩(zipped)文件夹”走 zipfldr，一个文件一个文件串行压缩。这里：
//!   1. 先把要压的树走一遍（NtQueryDirectoryFile），得到全部文件和文件夹；
//!   2. 不超过 `big` 的文件由工作线程各自读进内存、deflate（std.compress.flate，压缩后不变小就 store），
//!      然后用原子加法在输出文件里占一段位置，带偏移量的 WriteFile 直接写过去——线程之间不用排队；
//!   3. 更大的文件最后由一个线程流式压缩（不整个读进内存），本地文件头先占位、写完再回填大小；
//!   4. 写中央目录和结束记录（需要时 ZIP64）。
//! 名字一律 UTF-8（标志第 11 位），中央目录里带 NTFS 时间扩展字段（精确到 100 ns）。格式见 core/zip.zig。

const std = @import("std");
const windows = std.os.windows;
const core = @import("core");
const win32 = @import("win32.zig");
const nt = @import("nt.zig");
const dirscan = @import("dirscan.zig");

const zip = core.zip;
const flate = std.compress.flate;
const Allocator = std.mem.Allocator;

extern "kernel32" fn FileTimeToLocalFileTime(*const windows.FILETIME, *windows.FILETIME) callconv(.winapi) win32.BOOL;
extern "kernel32" fn FileTimeToDosDateTime(*const windows.FILETIME, *u16, *u16) callconv(.winapi) win32.BOOL;
/// fileapi.h：GetFileExInfoStandard（0）返回的结构
const WIN32_FILE_ATTRIBUTE_DATA = extern struct {
    dwFileAttributes: u32,
    ftCreationTime: windows.FILETIME,
    ftLastAccessTime: windows.FILETIME,
    ftLastWriteTime: windows.FILETIME,
    nFileSizeHigh: u32,
    nFileSizeLow: u32,
};
extern "kernel32" fn GetFileAttributesExW([*:0]const u16, u32, *WIN32_FILE_ATTRIBUTE_DATA) callconv(.winapi) win32.BOOL;

/// 超过这个大小的文件不整个读进内存，最后单独流式压缩。
pub const big: u64 = 16 * 1024 * 1024;

pub const Stats = struct {
    files: std.atomic.Value(u64) = .init(0),
    bytes_in: std.atomic.Value(u64) = .init(0),
    bytes_out: std.atomic.Value(u64) = .init(0),
    failed: std.atomic.Value(u64) = .init(0),
};

pub const Options = struct {
    threads: usize = 4,
    level: flate.Compress.Options = .default,
};

pub const Item = struct {
    /// UTF-8，`/` 分隔；文件夹以 `/` 结尾
    name: []u8,
    path: [:0]u16,
    size: u64,
    mtime: i64,
    attrs: u32,
    dir: bool,
};

/// 把 `srcs`（完整路径，文件或文件夹）压成 `dest`（不能已存在）。失败时删掉写了一半的 zip。
pub fn create(gpa: Allocator, srcs: []const []const u16, dest: [:0]const u16, opts: Options, stats: *Stats) !void {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // 1. 走树
    var items: std.ArrayList(Item) = .empty;
    try collect(gpa, arena, srcs, &items);

    // 2. 输出文件
    const out = win32.CreateFileW(dest, win32.GENERIC_WRITE | 0x00010000, 0, null, win32.CREATE_NEW, win32.FILE_ATTRIBUTE_NORMAL, null); // | DELETE
    if (out == win32.INVALID_HANDLE_VALUE) return if (windows.GetLastError() == .FILE_EXISTS) error.PathAlreadyExists else error.AccessDenied;
    defer windows.CloseHandle(out);
    errdefer _ = nt.markDelete(out, .posix);

    const entries = try arena.alloc(zip.NewEntry, items.items.len);
    var ctx: Ctx = .{ .gpa = gpa, .items = items.items, .entries = entries, .out = out, .level = opts.level, .stats = stats };

    // 文件夹条目先写（没有数据）
    for (items.items, entries) |it, *e| {
        e.* = .{ .name = it.name, .method = 0, .dos = dosTime(it.mtime), .attrs = it.attrs, .mtime = it.mtime };
        if (!it.dir) continue;
        e.offset = ctx.reserve(zip.localHeaderLen(e.*));
        var hb: [30 + 1024 + 20]u8 = undefined;
        if (e.name.len > 1024) return error.NameTooLong;
        try pwrite(out, zip.writeLocalHeader(&hb, e.*), e.offset);
    }
    // 小文件：大的先做（各线程负担更均匀）
    var small: std.ArrayList(u32) = .empty;
    var large: std.ArrayList(u32) = .empty;
    for (items.items, 0..) |it, i| {
        if (it.dir) continue;
        if (it.size > big) try large.append(arena, @intCast(i)) else try small.append(arena, @intCast(i));
    }
    std.mem.sort(u32, small.items, items.items, struct {
        fn gt(its: []const Item, a: u32, b: u32) bool {
            return its[a].size > its[b].size;
        }
    }.gt);
    ctx.work = small.items;
    const n = @max(1, @min(opts.threads, small.items.len));
    var pool: [32]std.Thread = undefined;
    var spawned: usize = 0;
    while (spawned + 1 < @min(n, pool.len)) : (spawned += 1) {
        pool[spawned] = std.Thread.spawn(.{ .stack_size = 1024 * 1024 }, Ctx.worker, .{&ctx}) catch break;
    }
    ctx.worker();
    for (pool[0..spawned]) |t| t.join();
    if (ctx.write_failed.load(.monotonic)) return error.WriteFailed;

    // 3. 大文件：流式
    if (large.items.len > 0) {
        const w = try Worker.init(gpa);
        defer w.deinit(gpa);
        for (large.items) |i| ctx.streamBig(w, i) catch |e| switch (e) {
            error.WriteFailed => return e,
            else => {
                _ = stats.failed.fetchAdd(1, .monotonic);
                entries[i].name = &.{}; // 不进中央目录
            },
        };
    }

    // 4. 中央目录 + 结束记录
    var cd: std.ArrayList(u8) = .empty;
    var count: u64 = 0;
    for (entries) |e| {
        if (e.name.len == 0) continue;
        try zip.appendCentral(arena, &cd, e);
        count += 1;
    }
    const cd_off = ctx.next.load(.monotonic);
    const cd_size = cd.items.len;
    try zip.appendEnd(arena, &cd, count, cd_off, cd_size);
    try pwrite(out, cd.items, cd_off);
}

/// 把 `srcs`（完整路径，文件或文件夹）连同文件夹里的全部内容列进 `items`（先文件夹本身，再里面的，
/// 按名字排序）。名字是压缩包里的相对路径（UTF-8，`/` 分隔，文件夹以 `/` 结尾）。新建 tar 也用它。
pub fn collect(gpa: Allocator, arena: Allocator, srcs: []const []const u16, items: *std.ArrayList(Item)) !void {
    const raw = try gpa.alignedAlloc(u8, .@"8", dirscan.buffer_size);
    defer gpa.free(raw);
    const buf: *align(8) [dirscan.buffer_size]u8 = raw[0..dirscan.buffer_size];
    for (srcs) |src| {
        var s = src;
        while (s.len > 3 and s[s.len - 1] == '\\') s = s[0 .. s.len - 1];
        const base = s[(std.mem.lastIndexOfScalar(u16, s, '\\') orelse return error.BadPathName) + 1 ..];
        if (base.len == 0) return error.BadPathName;
        const z = try arena.dupeSentinel(u16, s, 0);
        const a = win32.GetFileAttributesW(z);
        if (a == win32.INVALID_FILE_ATTRIBUTES) return error.FileNotFound;
        if (a & win32.FILE_ATTRIBUTE_DIRECTORY != 0) {
            const name = try nameOf(arena, &.{}, base, true);
            try items.append(arena, .{ .name = name, .path = z, .size = 0, .mtime = mtimeOfPath(z), .attrs = a, .dir = true });
            try walk(gpa, arena, z, name, items, buf);
        } else {
            var info: WIN32_FILE_ATTRIBUTE_DATA = undefined;
            const size, const mtime = if (GetFileAttributesExW(z, 0, &info).toBool())
                .{ @as(u64, info.nFileSizeHigh) << 32 | info.nFileSizeLow, ft(info.ftLastWriteTime) }
            else
                .{ 0, 0 };
            try items.append(arena, .{ .name = try nameOf(arena, &.{}, base, false), .path = z, .size = size, .mtime = mtime, .attrs = a, .dir = false });
        }
    }
}

fn walk(gpa: Allocator, arena: Allocator, dir: [:0]const u16, prefix: []const u8, items: *std.ArrayList(Item), buf: *align(8) [dirscan.buffer_size]u8) !void {
    var nb: [core.path.max_len + 8]u16 = undefined;
    const ntp = try core.path.toNt(&nb, dir);
    var list: core.entries.List = .{ .show_all = true };
    defer list.deinit(gpa);
    const never: std.atomic.Value(u32) = .init(0);
    try dirscan.scan(gpa, ntp, &list, buf, .{ .current = &never, .mine = 0 });
    try list.sort(gpa, .name, .asc);
    const s = list.items.slice();
    for (list.order.items) |i| {
        const a = s.items(.attrs)[i];
        const base = list.name(i);
        var pb: [core.path.max_len + 1]u16 = undefined;
        const full = core.path.join(pb[0..core.path.max_len], dir, base) catch return error.NameTooLong;
        const z = try arena.dupeSentinel(u16, full, 0);
        const name = try nameOf(arena, prefix, base, a.DIRECTORY);
        const attrs: u32 = @bitCast(a);
        if (a.DIRECTORY) {
            try items.append(arena, .{ .name = name, .path = z, .size = 0, .mtime = s.items(.mtime)[i], .attrs = attrs, .dir = true });
            // 联接、符号链接指向的文件夹不进去（资源管理器压缩时也不跟随，避免成环）
            if (!a.REPARSE_POINT) try walk(gpa, arena, z, name, items, buf);
        } else {
            try items.append(arena, .{ .name = name, .path = z, .size = s.items(.size)[i], .mtime = s.items(.mtime)[i], .attrs = attrs, .dir = false });
        }
    }
}

fn nameOf(arena: Allocator, prefix: []const u8, base: []const u16, dir: bool) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(arena, prefix);
    var tmp: [core.path.max_len * 3]u8 = undefined;
    const n = std.unicode.wtf16LeToWtf8(&tmp, base);
    try out.appendSlice(arena, tmp[0..n]);
    if (dir) try out.append(arena, '/');
    return out.items;
}

fn ft(f: windows.FILETIME) i64 {
    return @bitCast(@as(u64, f.dwHighDateTime) << 32 | f.dwLowDateTime);
}

fn mtimeOfPath(z: [:0]const u16) i64 {
    var info: WIN32_FILE_ATTRIBUTE_DATA = undefined;
    if (!GetFileAttributesExW(z, 0, &info).toBool()) return 0;
    return ft(info.ftLastWriteTime);
}

/// FILETIME（UTC）→ MS-DOS 日期时间（本地时间，2 秒精度），和资源管理器一样按本地时间写。
fn dosTime(mtime: i64) u32 {
    const u: u64 = @bitCast(mtime);
    const utc: windows.FILETIME = .{ .dwLowDateTime = @truncate(u), .dwHighDateTime = @truncate(u >> 32) };
    var local: windows.FILETIME = undefined;
    var d: u16 = 0;
    var t: u16 = 0;
    if (!FileTimeToLocalFileTime(&utc, &local).toBool() or !FileTimeToDosDateTime(&local, &d, &t).toBool()) return (1 << 21) | (1 << 16); // 1980-01-01
    return @as(u32, d) << 16 | t;
}

pub fn pwrite(h: windows.HANDLE, bytes: []const u8, offset: u64) error{WriteFailed}!void {
    var off = offset;
    var rest = bytes;
    while (rest.len > 0) {
        var ov: win32.OVERLAPPED = .{ .Offset = @truncate(off), .OffsetHigh = @truncate(off >> 32) };
        var w: u32 = 0;
        const chunk: u32 = @intCast(@min(rest.len, 1 << 30));
        if (!win32.WriteFile(h, rest.ptr, chunk, &w, &ov).toBool() or w == 0) return error.WriteFailed;
        rest = rest[w..];
        off += w;
    }
}

/// 每个线程一份：压缩器（约 224 KiB）、窗口、读入缓冲、压缩输出。
const Worker = struct {
    c: flate.Compress,
    window: [flate.max_window_len]u8,
    /// 大文件流式压缩时输出的缓冲
    window_out: [256 * 1024]u8,
    input: std.ArrayList(u8) = .empty,
    output: std.ArrayList(u8) = .empty,

    fn init(gpa: Allocator) !*Worker {
        const w = try gpa.create(Worker);
        w.input = .empty;
        w.output = .empty;
        return w;
    }

    fn deinit(w: *Worker, gpa: Allocator) void {
        w.input.deinit(gpa);
        w.output.deinit(gpa);
        gpa.destroy(w);
    }
};

const Ctx = struct {
    gpa: Allocator,
    items: []const Item,
    entries: []zip.NewEntry,
    out: windows.HANDLE,
    level: flate.Compress.Options,
    stats: *Stats,
    work: []const u32 = &.{},
    take: std.atomic.Value(usize) = .init(0),
    /// 输出文件里下一个空位置
    next: std.atomic.Value(u64) = .init(0),
    write_failed: std.atomic.Value(bool) = .init(false),

    fn reserve(c: *Ctx, len: u64) u64 {
        return c.next.fetchAdd(len, .monotonic);
    }

    fn worker(c: *Ctx) void {
        const w = Worker.init(c.gpa) catch {
            c.write_failed.store(true, .monotonic);
            return;
        };
        defer w.deinit(c.gpa);
        while (!c.write_failed.load(.monotonic)) {
            const k = c.take.fetchAdd(1, .monotonic);
            if (k >= c.work.len) return;
            const i = c.work[k];
            c.small(w, i) catch |e| switch (e) {
                error.WriteFailed => c.write_failed.store(true, .monotonic),
                else => {
                    _ = c.stats.failed.fetchAdd(1, .monotonic);
                    c.entries[i].name = &.{};
                },
            };
        }
    }

    fn small(c: *Ctx, w: *Worker, i: u32) !void {
        const it = c.items[i];
        const e = &c.entries[i];
        // 读整个文件
        const h = win32.CreateFileW(it.path, win32.GENERIC_READ, win32.FILE_SHARE_ALL, null, win32.OPEN_EXISTING, 0x08000000, null); // FILE_FLAG_SEQUENTIAL_SCAN
        if (h == win32.INVALID_HANDLE_VALUE) return error.OpenFailed;
        defer windows.CloseHandle(h);
        w.input.clearRetainingCapacity();
        try w.input.ensureTotalCapacity(c.gpa, @intCast(it.size + 1));
        while (true) {
            const room = w.input.unusedCapacitySlice();
            if (room.len == 0) {
                try w.input.ensureUnusedCapacity(c.gpa, 64 * 1024); // 文件变大了
                continue;
            }
            var got: u32 = 0;
            if (!win32.ReadFile(h, room.ptr, @intCast(@min(room.len, 1 << 30)), &got, null).toBool()) return error.ReadFailed;
            if (got == 0) break;
            w.input.items.len += got;
        }
        const data = w.input.items;
        e.size = data.len;
        e.crc = core.crc32.Crc32.hash(data);
        var payload: []const u8 = data;
        e.method = 0;
        if (data.len > 0) {
            w.output.clearRetainingCapacity();
            try w.output.ensureTotalCapacity(c.gpa, data.len / 2 + 4096);
            var aw: std.Io.Writer.Allocating = .fromArrayList(c.gpa, &w.output);
            const r = zip.deflate(&w.c, &w.window, data, &aw.writer, c.level);
            w.output = aw.toArrayList();
            r catch return error.OutOfMemory;
            if (w.output.items.len < data.len) {
                payload = w.output.items;
                e.method = 8;
            }
        }
        e.csize = payload.len;
        var hb: [30 + 1024 + 20]u8 = undefined;
        if (e.name.len > 1024) return error.NameTooLong;
        const hdr = zip.writeLocalHeader(&hb, e.*);
        e.offset = c.reserve(hdr.len + payload.len);
        try pwrite(c.out, hdr, e.offset);
        try pwrite(c.out, payload, e.offset + hdr.len);
        _ = c.stats.files.fetchAdd(1, .monotonic);
        _ = c.stats.bytes_in.fetchAdd(data.len, .monotonic);
        _ = c.stats.bytes_out.fetchAdd(hdr.len + payload.len, .monotonic);
    }

    /// 大文件：本地头占位（带 ZIP64 字段），边读边压边写，最后回填 CRC 和大小。
    fn streamBig(c: *Ctx, w: *Worker, i: u32) !void {
        const it = c.items[i];
        const e = &c.entries[i];
        e.zip64_local = true;
        e.method = 8;
        const h = win32.CreateFileW(it.path, win32.GENERIC_READ, win32.FILE_SHARE_ALL, null, win32.OPEN_EXISTING, 0x08000000, null);
        if (h == win32.INVALID_HANDLE_VALUE) return error.OpenFailed;
        defer windows.CloseHandle(h);
        var hb: [30 + 1024 + 20]u8 = undefined;
        if (e.name.len > 1024) return error.NameTooLong;
        e.offset = c.next.load(.monotonic);
        const hdr_len = zip.localHeaderLen(e.*);
        var pw: PosWriter = .{ .h = c.out, .at = e.offset + hdr_len, .writer = .{ .buffer = &w.window_out, .vtable = &.{ .drain = PosWriter.drain } } };
        var crc = core.crc32.Crc32.init();
        var size: u64 = 0;
        w.c = flate.Compress.init(&pw.writer, &w.window, .raw, c.level) catch return error.WriteFailed;
        var rbuf: [256 * 1024]u8 = undefined;
        while (true) {
            var got: u32 = 0;
            if (!win32.ReadFile(h, &rbuf, rbuf.len, &got, null).toBool()) return error.ReadFailed;
            if (got == 0) break;
            crc.update(rbuf[0..got]);
            size += got;
            w.c.writer.writeAll(rbuf[0..got]) catch return error.WriteFailed;
        }
        w.c.finish() catch return error.WriteFailed;
        pw.writer.flush() catch return error.WriteFailed;
        e.crc = crc.final();
        e.size = size;
        e.csize = pw.at - (e.offset + hdr_len);
        try pwrite(c.out, zip.writeLocalHeader(&hb, e.*), e.offset);
        c.next.store(pw.at, .monotonic);
        _ = c.stats.files.fetchAdd(1, .monotonic);
        _ = c.stats.bytes_in.fetchAdd(size, .monotonic);
        _ = c.stats.bytes_out.fetchAdd(pw.at - e.offset, .monotonic);
    }
};

/// std.Io.Writer → 从某个偏移开始顺序写（带偏移的 WriteFile）。
const PosWriter = struct {
    h: windows.HANDLE,
    at: u64,
    writer: std.Io.Writer,

    fn put(self: *PosWriter, bytes: []const u8) std.Io.Writer.Error!void {
        pwrite(self.h, bytes, self.at) catch return error.WriteFailed;
        self.at += bytes.len;
    }

    fn drain(w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        const self: *PosWriter = @alignCast(@fieldParentPtr("writer", w));
        try self.put(w.buffered());
        w.end = 0;
        var n: usize = 0;
        for (data[0 .. data.len - 1]) |d| {
            try self.put(d);
            n += d.len;
        }
        const last = data[data.len - 1];
        for (0..splat) |_| {
            try self.put(last);
            n += last.len;
        }
        return n;
    }
};
