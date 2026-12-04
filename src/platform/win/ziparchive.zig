//! 把压缩包当文件夹用：整个文件映射进内存（CreateFileMappingW + MapViewOfFile）。
//!   * zip：中央目录交给 core/zip.zig 解析，名字没有 UTF-8 标志的按 OEM 代码页（和资源管理器一样）；
//!   * tar（.tar、.tar.gz / .tgz、.tar.xz / .txz、.tar.zst / .tzst）：压缩的先整个解到内存（core/tar.zig，
//!     Zig 标准库的解压器），条目记下数据在解开的字节里的偏移，名字按 UTF-8；
//!   * 7z：打开时只读头（core/sevenzip.zig），解压时才把用到的“文件夹”（7z 的解压单元）
//!     解到内存，几个文件夹各一个线程并行解，然后和 tar 一样切片写出；
//!   * RAR（RAR4、RAR5）：交给 Windows 自带的 libarchive（archiveint.dll，见 libarchive.zig），
//!     打开时只读头，解压时从头顺序读一遍（RAR 的固实压缩只能顺序解），只写选中的项。
//! 名字一次性转成 UTF-16。解压时每个文件一个任务，多线程并行（zip 每个线程自己的 flate 窗口；
//! tar 直接切片写出），写完设回修改时间和属性。

const std = @import("std");
const windows = std.os.windows;
const core = @import("core");
const win32 = @import("win32.zig");
const nt = @import("nt.zig");
const libarchive = @import("libarchive.zig");

const zip = core.zip;
const Allocator = std.mem.Allocator;

extern "kernel32" fn CreateFileMappingW(windows.HANDLE, ?*anyopaque, u32, u32, u32, ?[*:0]const u16) callconv(.winapi) ?windows.HANDLE;
extern "kernel32" fn MapViewOfFile(windows.HANDLE, u32, u32, u32, usize) callconv(.winapi) ?[*]const u8;
extern "kernel32" fn UnmapViewOfFile(*const anyopaque) callconv(.winapi) win32.BOOL;
extern "kernel32" fn GetFileSizeEx(windows.HANDLE, *i64) callconv(.winapi) win32.BOOL;
extern "kernel32" fn DosDateTimeToFileTime(u16, u16, *windows.FILETIME) callconv(.winapi) win32.BOOL;
extern "kernel32" fn LocalFileTimeToFileTime(*const windows.FILETIME, *windows.FILETIME) callconv(.winapi) win32.BOOL;
extern "kernel32" fn SetFileTime(windows.HANDLE, ?*const windows.FILETIME, ?*const windows.FILETIME, ?*const windows.FILETIME) callconv(.winapi) win32.BOOL;
extern "kernel32" fn CreateDirectoryW([*:0]const u16, ?*anyopaque) callconv(.winapi) win32.BOOL;
const PAGE_READONLY = 0x02; // winnt.h
const FILE_MAP_READ = 0x0004; // memoryapi.h：SECTION_MAP_READ
const CP_ACP = 0;
const CP_OEMCP = 1;
const CP_UTF8 = 65001;
const FILE_SHARE_READ = 1;
const FILE_SHARE_DELETE = 4;
const GENERIC_READ: u32 = 0x80000000;
/// 压缩的 tar 解到内存的上限（再大的请先解压出来）
pub const max_unpacked: usize = 2 << 30;

pub const Entry = struct {
    src: union(enum) {
        zip: zip.Entry,
        /// 数据在 `Archive.bytes` 里的偏移
        tar: usize,
        /// 7z：所在文件夹（null = 空文件）和在文件夹解开后的数据里的偏移
        seven: struct { folder: ?u32, off: u64, crc: ?u32 },
        /// RAR：在压缩包里是第几项（libarchive 读头的顺序）
        rar: u32,
    },
    /// 解开后的大小
    size: u64,
    /// 规范化后的相对路径，`\` 分隔
    name: []const u16,
    dir: bool,
    /// FILETIME（UTC）
    mtime: i64,
    attrs: u32,
};

pub const Archive = struct {
    gpa: Allocator,
    path: []u16,
    file: windows.HANDLE,
    map: windows.HANDLE,
    /// 映射的文件内容（tar 压缩包是它解开后的内容，在 `unpacked`）
    bytes: []const u8,
    mapped: []const u8,
    unpacked: ?[]u8 = null,
    seven: ?core.sevenzip.Db = null,
    rar: bool = false,
    entries: []Entry,
    names: []u16,

    pub fn open(gpa: Allocator, path: []const u16) !*Archive {
        var zbuf: [core.path.max_len + 1]u16 = undefined;
        if (path.len >= zbuf.len) return error.NameTooLong;
        @memcpy(zbuf[0..path.len], path);
        zbuf[path.len] = 0;
        const file = win32.CreateFileW(zbuf[0..path.len :0], GENERIC_READ, FILE_SHARE_READ | FILE_SHARE_DELETE, null, win32.OPEN_EXISTING, 0, null);
        if (file == win32.INVALID_HANDLE_VALUE) return error.OpenFailed;
        errdefer windows.CloseHandle(file);
        var size: i64 = 0;
        if (!GetFileSizeEx(file, &size).toBool() or size < 22) return error.NotZip;
        if (@as(u64, @intCast(size)) > std.math.maxInt(usize)) return error.NotZip;
        const map = CreateFileMappingW(file, null, PAGE_READONLY, 0, 0, null) orelse return error.OpenFailed;
        errdefer windows.CloseHandle(map);
        const view = MapViewOfFile(map, FILE_MAP_READ, 0, 0, 0) orelse return error.OpenFailed;
        const mapped = view[0..@intCast(size)];
        errdefer _ = UnmapViewOfFile(view);

        var list: std.ArrayList(Entry) = .empty;
        defer list.deinit(gpa);
        var names: std.ArrayList(u16) = .empty;
        defer names.deinit(gpa);
        var offsets: std.ArrayList([2]usize) = .empty;
        defer offsets.deinit(gpa);
        var bytes: []const u8 = mapped;
        var unpacked: ?[]u8 = null;
        errdefer if (unpacked) |u| std.heap.page_allocator.free(u);
        var seven: ?core.sevenzip.Db = null;
        errdefer if (seven) |*db| db.deinit();
        const rar = libarchive.isRar(mapped);
        if (rar) {
            try listRar(gpa, mapped, &list, &names, &offsets);
        } else if (core.sevenzip.detect(mapped)) {
            seven = core.sevenzip.open(gpa, mapped) catch |e| return switch (e) {
                error.OutOfMemory => error.OutOfMemory,
                error.TooBig => error.ArchiveTooBig,
                error.Unsupported => error.UnsupportedArchive,
                error.Encrypted => error.EncryptedArchive,
                error.BadArchive => error.BadArchive,
            };
            var u8buf: std.ArrayList(u8) = .empty;
            defer u8buf.deinit(gpa);
            for (seven.?.files) |f| {
                u8buf.clearRetainingCapacity();
                try u8buf.resize(gpa, f.name.len * 3);
                const m = std.unicode.utf16LeToUtf8(u8buf.items, f.name) catch continue; // 不成对的代理项：跳过这一项
                const clean = zip.cleanName(u8buf.items[0..m]) orelse continue;
                if (clean.len == 0) continue;
                const start = names.items.len;
                try appendName(gpa, &names, clean, CP_UTF8);
                try offsets.append(gpa, .{ start, names.items.len });
                const attrs: u32 = f.attrs orelse (if (f.dir) @as(u32, 0x10) else 0x20);
                try list.append(gpa, .{ .src = .{ .seven = .{ .folder = f.folder, .off = f.off, .crc = f.crc } }, .size = f.size, .name = &.{}, .dir = f.dir, .mtime = @bitCast(f.mtime), .attrs = attrs });
            }
        } else if (core.filetype.isZip(path)) {
            const a = try zip.Archive.open(mapped);
            var it = a.iterator();
            while (try it.next()) |e| {
                const clean = zip.cleanName(e.name) orelse continue;
                if (clean.len == 0) continue;
                const start = names.items.len;
                try appendName(gpa, &names, clean, if (e.utf8) CP_UTF8 else CP_OEMCP);
                try offsets.append(gpa, .{ start, names.items.len });
                try list.append(gpa, .{ .src = .{ .zip = e }, .size = e.size, .name = &.{}, .dir = e.isDir(), .mtime = mtimeOf(e), .attrs = e.winAttrs() });
            }
        } else {
            const kind = core.tar.detect(mapped) orelse return error.NotArchive;
            if (kind != .plain) {
                unpacked = core.tar.decompress(std.heap.page_allocator, kind, mapped, max_unpacked, std.Thread.getCpuCount() catch 1) catch |e| return switch (e) {
                    error.OutOfMemory => error.OutOfMemory,
                    error.TooBig => error.ArchiveTooBig,
                    error.BadData => error.BadArchive,
                };
                bytes = unpacked.?;
            }
            var items: std.ArrayList(core.tar.Item) = .empty;
            defer items.deinit(gpa);
            var raw_names: std.ArrayList(u8) = .empty;
            defer raw_names.deinit(gpa);
            core.tar.list(gpa, bytes, &items, &raw_names) catch |e| return switch (e) {
                error.OutOfMemory => error.OutOfMemory,
                else => error.BadArchive,
            };
            for (items.items) |e| {
                const start = names.items.len;
                // tar 的名字一般是 UTF-8（PAX 头就是）；不是合法 UTF-8 的按系统 ANSI 代码页（Windows 上 bsdtar 写 ustar 头的做法）
                try appendName(gpa, &names, e.name, if (std.unicode.utf8ValidateSlice(e.name)) CP_UTF8 else CP_ACP);
                try offsets.append(gpa, .{ start, names.items.len });
                // 只读：属主没有写权限；文件夹 0x10，文件 0x20（存档）
                const ro: u32 = if (e.mode != 0 and e.mode & 0o200 == 0) 0x01 else 0;
                try list.append(gpa, .{ .src = .{ .tar = e.off }, .size = e.size, .name = &.{}, .dir = e.dir, .mtime = core.tar.unixToFiletime(e.mtime), .attrs = (if (e.dir) @as(u32, 0x10) else 0x20) | ro });
            }
        }
        const self = try gpa.create(Archive);
        errdefer gpa.destroy(self);
        self.* = .{
            .gpa = gpa,
            .path = try gpa.dupe(u16, path),
            .file = file,
            .map = map,
            .bytes = bytes,
            .mapped = mapped,
            .unpacked = unpacked,
            .seven = seven,
            .rar = rar,
            .names = try names.toOwnedSlice(gpa),
            .entries = try list.toOwnedSlice(gpa),
        };
        for (self.entries, offsets.items) |*e, o| e.name = self.names[o[0]..o[1]];
        return self;
    }

    pub fn close(self: *Archive) void {
        _ = UnmapViewOfFile(self.mapped.ptr);
        if (self.unpacked) |u| std.heap.page_allocator.free(u);
        if (self.seven) |*db| db.deinit();
        windows.CloseHandle(self.map);
        windows.CloseHandle(self.file);
        self.gpa.free(self.entries);
        self.gpa.free(self.names);
        self.gpa.free(self.path);
        self.gpa.destroy(self);
    }

    /// `inner`（zip 里的相对文件夹，`\` 分隔，空 = 根）下的直接子项，追加到 `out`。
    /// 没有自己条目的中间文件夹（很多 zip 只记文件）也列出来。
    pub fn listDir(self: *const Archive, gpa: Allocator, inner: []const u16, out: *core.entries.List) !void {
        var seen: std.StringHashMapUnmanaged(void) = .empty;
        defer seen.deinit(gpa);
        for (self.entries) |e| {
            const rest = childOf(e.name, inner) orelse continue;
            if (std.mem.indexOfScalar(u16, rest, '\\')) |slash| {
                const d = rest[0..slash];
                const key = std.mem.sliceAsBytes(d);
                if ((try seen.getOrPut(gpa, key)).found_existing) continue;
                try out.append(gpa, d, .{ .attrs = .{ .DIRECTORY = true }, .size = 0, .mtime = 0 });
            } else {
                if (e.dir) {
                    const key = std.mem.sliceAsBytes(rest);
                    if ((try seen.getOrPut(gpa, key)).found_existing) continue;
                }
                try out.append(gpa, rest, .{ .attrs = @bitCast(e.attrs), .size = if (e.dir) 0 else e.size, .mtime = e.mtime });
            }
        }
    }

    /// 文件夹是否存在（有自己的条目，或者有条目在它下面）。
    pub fn hasDir(self: *const Archive, inner: []const u16) bool {
        if (inner.len == 0) return true;
        for (self.entries) |e| {
            if (childOf(e.name, inner) != null) return true;
            if (e.dir and eqlFold(e.name, inner)) return true;
        }
        return false;
    }
};

/// `name` 在文件夹 `dir` 下时返回相对 `dir` 的剩余部分。
fn childOf(name: []const u16, dir: []const u16) ?[]const u16 {
    if (dir.len == 0) return name;
    if (name.len <= dir.len + 1 or name[dir.len] != '\\') return null;
    if (!eqlFold(name[0..dir.len], dir)) return null;
    return name[dir.len + 1 ..];
}

fn eqlFold(a: []const u16, b: []const u16) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| if (core.search.fold(x) != core.search.fold(y)) return false;
    return true;
}

/// RAR 的目录：libarchive 一项一项读头（数据不解），名字是 UTF-16。
fn listRar(gpa: Allocator, mapped: []const u8, list: *std.ArrayList(Entry), names: *std.ArrayList(u16), offsets: *std.ArrayList([2]usize)) !void {
    if (!libarchive.available()) return error.RarUnavailable;
    const r = try libarchive.Reader.open(mapped);
    defer r.close();
    var u8buf: std.ArrayList(u8) = .empty;
    defer u8buf.deinit(gpa);
    var index: u32 = 0;
    while (try r.next()) |e| : (index += 1) {
        if (libarchive.encrypted(e)) return error.EncryptedArchive;
        u8buf.clearRetainingCapacity();
        const raw: []const u8 = switch (libarchive.name(e) orelse continue) {
            .utf8 => |n| n,
            .utf16 => |n| blk: {
                try u8buf.resize(gpa, n.len * 3);
                const m = std.unicode.utf16LeToUtf8(u8buf.items, n) catch continue;
                break :blk u8buf.items[0..m];
            },
        };
        const clean = zip.cleanName(raw) orelse continue;
        if (clean.len == 0) continue;
        const start = names.items.len;
        try appendName(gpa, names, clean, CP_UTF8);
        try offsets.append(gpa, .{ start, names.items.len });
        const dir = libarchive.isDir(e);
        const mtime = if (libarchive.mtime(e)) |t| core.tar.unixToFiletime(t) else 0;
        try list.append(gpa, .{ .src = .{ .rar = index }, .size = if (dir) 0 else libarchive.size(e), .name = &.{}, .dir = dir, .mtime = mtime, .attrs = if (dir) 0x10 else 0x20 });
    }
}

fn appendName(gpa: Allocator, out: *std.ArrayList(u16), raw: []const u8, cp: u32) !void {
    const n = win32.MultiByteToWideChar(cp, 0, raw.ptr, @intCast(raw.len), null, 0);
    if (n <= 0) return error.BadName;
    const dst = try out.addManyAsSlice(gpa, @intCast(n));
    _ = win32.MultiByteToWideChar(cp, 0, raw.ptr, @intCast(raw.len), dst.ptr, n);
    for (dst) |*c| {
        if (c.* == '/') c.* = '\\';
    }
}

fn mtimeOf(e: zip.Entry) i64 {
    if (e.mtime) |t| return t;
    var local: windows.FILETIME = undefined;
    var utc: windows.FILETIME = undefined;
    if (!DosDateTimeToFileTime(@truncate(e.dos >> 16), @truncate(e.dos), &local).toBool()) return 0;
    if (!LocalFileTimeToFileTime(&local, &utc).toBool()) return 0;
    return @bitCast(@as(u64, utc.dwHighDateTime) << 32 | utc.dwLowDateTime);
}

// ---------------------------------------------------------------- 解压

pub const Stats = struct {
    files: std.atomic.Value(u64) = .init(0),
    bytes: std.atomic.Value(u64) = .init(0),
    failed: std.atomic.Value(u64) = .init(0),
    /// 目标已存在、没有覆盖
    skipped: std.atomic.Value(u64) = .init(0),
};

/// 把 `picks`（相对 `strip` 的名字；空表示 `strip` 下的全部）解压到 `dest`，选中的文件夹连同里面的一切。
/// `strip` 是当前所在的 zip 内文件夹，目标里的相对路径去掉它。已存在的文件不覆盖（计入 skipped）。
pub fn extract(gpa: Allocator, a: *const Archive, picks: []const []const u16, strip: []const u16, dest: []const u16, threads: usize, stats: *Stats) !void {
    // 1. 展开成要写的文件 + 要建的文件夹
    var files: std.ArrayList(usize) = .empty;
    defer files.deinit(gpa);
    var dirs: std.ArrayList([]const u16) = .empty;
    defer dirs.deinit(gpa);
    for (a.entries, 0..) |e, i| {
        const rel = childOf(e.name, strip) orelse continue;
        var picked = picks.len == 0;
        for (picks) |top| {
            if (eqlFold(rel, top) or (rel.len > top.len and rel[top.len] == '\\' and eqlFold(rel[0..top.len], top))) {
                picked = true;
                break;
            }
        }
        if (!picked) continue;
        if (e.dir) try dirs.append(gpa, rel) else try files.append(gpa, i);
    }
    // 2. 文件夹：自己的条目，加上每个文件的上级（短的先建）
    var pbuf: [core.path.max_len + 1]u16 = undefined;
    for (files.items) |i| {
        const rel = childOf(a.entries[i].name, strip).?;
        if (std.mem.lastIndexOfScalar(u16, rel, '\\')) |s| try dirs.append(gpa, rel[0..s]);
    }
    std.mem.sort([]const u16, dirs.items, {}, struct {
        fn lt(_: void, x: []const u16, y: []const u16) bool {
            return x.len < y.len;
        }
    }.lt);
    ensureDir(&pbuf, dest);
    for (dirs.items) |d| {
        const p = join(&pbuf, dest, d) orelse continue;
        mkdirs(&pbuf, p.len, dest.len);
    }
    // 3. 文件：大的先做，多线程
    if (a.seven != null) return extractSeven(gpa, a, files.items, strip, dest, threads, stats);
    if (a.rar) return extractRar(gpa, a, files.items, strip, dest, stats);
    writeFiles(a, files.items, &.{}, strip, dest, threads, stats);
}

fn writeFiles(a: *const Archive, files: []usize, folders: []const ?[]u8, strip: []const u16, dest: []const u16, threads: usize, stats: *Stats) void {
    std.mem.sort(usize, files, a, struct {
        fn gt(arc: *const Archive, x: usize, y: usize) bool {
            return arc.entries[x].size > arc.entries[y].size;
        }
    }.gt);
    var ctx: Ctx = .{ .a = a, .files = files, .folders = folders, .strip = strip, .dest = dest, .stats = stats };
    runPool(threads, files.len, Ctx.worker, &ctx);
}

fn runPool(threads: usize, jobs: usize, comptime f: anytype, ctx: anytype) void {
    const n = @max(1, @min(threads, jobs));
    var pool: [32]std.Thread = undefined;
    var spawned: usize = 0;
    while (spawned + 1 < @min(n, pool.len)) : (spawned += 1) {
        pool[spawned] = std.Thread.spawn(.{ .stack_size = 512 * 1024 }, f, .{ctx}) catch break;
    }
    f(ctx);
    for (pool[0..spawned]) |t| t.join();
}

/// 7z：要用到的文件夹分批解到内存（每批解开后合计不超过 max_unpacked），每批里各文件夹一个线程并行解，
/// 解完写出这一批的文件，再放掉内存。
fn extractSeven(gpa: Allocator, a: *const Archive, files: []usize, strip: []const u16, dest: []const u16, threads: usize, stats: *Stats) !void {
    const db = &a.seven.?;
    const bufs = try gpa.alloc(?[]u8, db.folders.len);
    defer gpa.free(bufs);
    @memset(bufs, null);
    // 按文件夹排序（空文件排最前，放在第一批）
    std.mem.sort(usize, files, a, struct {
        fn lt(arc: *const Archive, x: usize, y: usize) bool {
            const fx = arc.entries[x].src.seven.folder orelse return arc.entries[y].src.seven.folder != null;
            const fy = arc.entries[y].src.seven.folder orelse return false;
            return fx < fy;
        }
    }.lt);
    var start: usize = 0;
    while (start < files.len) {
        // 这一批：从 start 起，文件夹累计不超过上限（至少一个）
        var end = start;
        var total: u64 = 0;
        var batch: std.ArrayList(u32) = .empty;
        defer batch.deinit(gpa);
        while (end < files.len) {
            const f = a.entries[files[end]].src.seven.folder orelse {
                end += 1;
                continue;
            };
            if (batch.items.len == 0 or batch.items[batch.items.len - 1] != f) {
                const size = db.folders[f].unpackSize();
                if (size > max_unpacked) return error.ArchiveTooBig;
                if (batch.items.len > 0 and total + size > max_unpacked) break;
                total += size;
                try batch.append(gpa, f);
            }
            end += 1;
        }
        var dctx: DecodeCtx = .{ .gpa = gpa, .a = a, .folders = batch.items, .bufs = bufs, .threads_each = @max(1, threads / batch.items.len) };
        runPool(threads, batch.items.len, DecodeCtx.worker, &dctx);
        defer for (batch.items) |f| if (bufs[f]) |b| {
            std.heap.page_allocator.free(b);
            bufs[f] = null;
        };
        const code = dctx.err.load(.monotonic);
        if (code != 0) return @errorFromInt(code);
        writeFiles(a, files[start..end], bufs, strip, dest, threads, stats);
        start = end;
    }
}

/// RAR：从头顺序读一遍，读到选中的项就写出来（固实 RAR 只能这样解；不是固实的，没选的项 libarchive 直接跳过数据）。
fn extractRar(gpa: Allocator, a: *const Archive, files: []const usize, strip: []const u16, dest: []const u16, stats: *Stats) !void {
    if (files.len == 0) return;
    var last: u32 = 0;
    for (files) |i| last = @max(last, a.entries[i].src.rar);
    const want = try gpa.alloc(?usize, last + 1);
    defer gpa.free(want);
    @memset(want, null);
    for (files) |i| want[a.entries[i].src.rar] = i;
    const buf = try std.heap.page_allocator.alloc(u8, 512 * 1024);
    defer std.heap.page_allocator.free(buf);
    const pbuf = try gpa.create([core.path.max_len + 1]u16);
    defer gpa.destroy(pbuf);
    const r = try libarchive.Reader.open(a.mapped);
    defer r.close();
    var index: u32 = 0;
    var left = files.len;
    while (left > 0) : (index += 1) {
        _ = (try r.next()) orelse break;
        if (index > last) break;
        const i = want[index] orelse continue;
        left -= 1;
        const e = a.entries[i];
        const p = join(pbuf, dest, childOf(e.name, strip).?) orelse {
            _ = stats.failed.fetchAdd(1, .monotonic);
            continue;
        };
        switch (writeOne(a, e, &.{}, p, buf, null, r)) {
            .ok => {
                _ = stats.files.fetchAdd(1, .monotonic);
                _ = stats.bytes.fetchAdd(e.size, .monotonic);
            },
            .exists => _ = stats.skipped.fetchAdd(1, .monotonic),
            .failed => _ = stats.failed.fetchAdd(1, .monotonic),
        }
    }
    // 没走到的（压缩包在读的过程中坏了）算失败
    _ = stats.failed.fetchAdd(left, .monotonic);
}

const DecodeCtx = struct {
    gpa: Allocator,
    a: *const Archive,
    folders: []const u32,
    bufs: []?[]u8,
    /// 每个文件夹内部再用几个线程（LZMA2 分段并行）
    threads_each: usize,
    next: std.atomic.Value(usize) = .init(0),
    /// 第一个错误（@intFromError，0 = 没有）
    err: std.atomic.Value(@Int(.unsigned, @bitSizeOf(anyerror))) = .init(0),

    fn worker(c: *DecodeCtx) void {
        const db = &c.a.seven.?;
        while (true) {
            const k = c.next.fetchAdd(1, .monotonic);
            if (k >= c.folders.len) return;
            const fi = c.folders[k];
            const f = db.folders[fi];
            const buf = std.heap.page_allocator.alloc(u8, @intCast(f.unpackSize())) catch |e| return c.fail(e);
            core.sevenzip.unpackFolder(c.gpa, c.a.mapped, db.packs, f, buf, c.threads_each) catch |e| {
                std.heap.page_allocator.free(buf);
                return c.fail(switch (e) {
                    error.Unsupported => error.UnsupportedArchive,
                    error.Encrypted => error.EncryptedArchive,
                    error.TooBig => error.ArchiveTooBig,
                    error.OutOfMemory => error.OutOfMemory,
                    error.BadArchive => error.BadArchive,
                });
            };
            c.bufs[fi] = buf;
        }
    }

    fn fail(c: *DecodeCtx, e: anyerror) void {
        _ = c.err.cmpxchgStrong(0, @intFromError(e), .monotonic, .monotonic);
    }
};

const Ctx = struct {
    a: *const Archive,
    files: []const usize,
    /// 7z 解开的文件夹（按文件夹编号）
    folders: []const ?[]u8,
    strip: []const u16,
    dest: []const u16,
    stats: *Stats,
    next: std.atomic.Value(usize) = .init(0),

    fn worker(c: *Ctx) void {
        var pbuf: [core.path.max_len + 1]u16 = undefined;
        var wbuf: [256 * 1024]u8 = undefined;
        var scratch: zip.Scratch = .{ .gpa = std.heap.page_allocator }; // 解码表、整条输出缓冲：每个线程一份
        defer scratch.deinit();
        while (true) {
            const k = c.next.fetchAdd(1, .monotonic);
            if (k >= c.files.len) return;
            const e = c.a.entries[c.files[k]];
            const rel = childOf(e.name, c.strip).?;
            const p = join(&pbuf, c.dest, rel) orelse {
                _ = c.stats.failed.fetchAdd(1, .monotonic);
                continue;
            };
            switch (writeOne(c.a, e, c.folders, p, &wbuf, &scratch, null)) {
                .ok => {
                    _ = c.stats.files.fetchAdd(1, .monotonic);
                    _ = c.stats.bytes.fetchAdd(e.size, .monotonic);
                },
                .exists => _ = c.stats.skipped.fetchAdd(1, .monotonic),
                .failed => _ = c.stats.failed.fetchAdd(1, .monotonic),
            }
        }
    }
};

const WriteResult = enum { ok, exists, failed };

/// `rar`：RAR 的读取器，正停在这一项上（只有 RAR 才有）。
fn writeOne(a: *const Archive, e: Entry, folders: []const ?[]u8, path: [:0]const u16, buf: []u8, scratch: ?*zip.Scratch, rar: ?libarchive.Reader) WriteResult {
    const h = win32.CreateFileW(path, win32.GENERIC_WRITE | 0x00010000, 0, null, win32.CREATE_NEW, win32.FILE_ATTRIBUTE_NORMAL, null); // | DELETE：失败时删掉半截文件
    if (h == win32.INVALID_HANDLE_VALUE) {
        return if (windows.GetLastError() == .FILE_EXISTS) .exists else .failed;
    }
    defer windows.CloseHandle(h);
    var fw: FileWriter = .init(h, buf);
    const ok = switch (e.src) {
        .zip => |z| if (zip.extractWith(a.bytes, z, &fw.writer, scratch.?)) true else |_| false,
        .tar => |off| blk: {
            fw.writer.writeAll(a.bytes[off..][0..@intCast(e.size)]) catch break :blk false;
            fw.writer.flush() catch break :blk false;
            break :blk true;
        },
        .seven => |sv| blk: {
            if (sv.folder == null) break :blk true; // 空文件
            const data = folders[sv.folder.?] orelse break :blk false;
            if (sv.off > data.len or e.size > data.len - sv.off) break :blk false;
            const bytes = data[@intCast(sv.off)..][0..@intCast(e.size)];
            if (sv.crc) |c| if (core.crc32.Crc32.hash(bytes) != c) break :blk false;
            fw.writer.writeAll(bytes) catch break :blk false;
            fw.writer.flush() catch break :blk false;
            break :blk true;
        },
        .rar => blk: {
            // 直接读进写缓冲：libarchive 解出来的就是要写的（CRC 它自己校验，不对 read 返回错误）
            const r = rar orelse break :blk false;
            var total: u64 = 0;
            while (true) {
                const dst = fw.writer.writableSliceGreedy(1) catch break :blk false;
                const n = r.read(dst) catch break :blk false;
                if (n == 0) break;
                fw.writer.advance(n);
                total += n;
            }
            fw.writer.flush() catch break :blk false;
            break :blk total == e.size;
        },
    };
    if (!ok) {
        _ = nt.markDelete(h, .posix);
        return .failed;
    }
    if (e.mtime != 0) {
        const u: u64 = @bitCast(e.mtime);
        const ft: windows.FILETIME = .{ .dwLowDateTime = @truncate(u), .dwHighDateTime = @truncate(u >> 32) };
        _ = SetFileTime(h, null, null, &ft);
    }
    // 只读、隐藏、系统：关掉句柄之后再设（只读文件不影响已经打开的写句柄，但保险起见）
    const extra = e.attrs & 0x07;
    if (extra != 0) _ = win32.SetFileAttributesW(path, extra | 0x20);
    return .ok;
}

/// std.Io.Writer → WriteFile。
const FileWriter = struct {
    h: windows.HANDLE,
    writer: std.Io.Writer,

    fn init(h: windows.HANDLE, buf: []u8) FileWriter {
        return .{ .h = h, .writer = .{ .buffer = buf, .vtable = &.{ .drain = drain } } };
    }

    fn put(h: windows.HANDLE, bytes: []const u8) std.Io.Writer.Error!void {
        var rest = bytes;
        while (rest.len > 0) {
            var w: u32 = 0;
            const chunk: u32 = @intCast(@min(rest.len, 1 << 30));
            if (!win32.WriteFile(h, rest.ptr, chunk, &w, null).toBool() or w == 0) return error.WriteFailed;
            rest = rest[w..];
        }
    }

    fn drain(w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        const self: *FileWriter = @alignCast(@fieldParentPtr("writer", w));
        try put(self.h, w.buffered());
        w.end = 0;
        var n: usize = 0;
        for (data[0 .. data.len - 1]) |d| {
            try put(self.h, d);
            n += d.len;
        }
        const last = data[data.len - 1];
        for (0..splat) |_| {
            try put(self.h, last);
            n += last.len;
        }
        return n;
    }
};

fn join(buf: *[core.path.max_len + 1]u16, dir: []const u16, rel: []const u16) ?[:0]const u16 {
    const p = core.path.join(buf[0..core.path.max_len], dir, rel) catch return null;
    buf[p.len] = 0;
    return buf[0..p.len :0];
}

fn ensureDir(buf: *[core.path.max_len + 1]u16, dir: []const u16) void {
    if (dir.len >= buf.len) return;
    @memcpy(buf[0..dir.len], dir);
    buf[dir.len] = 0;
    mkdirs(buf, dir.len, 3);
}

/// 逐级建 `buf[0..len]`（从 `from` 之后的那一段开始），已存在的跳过。
fn mkdirs(buf: *[core.path.max_len + 1]u16, len: usize, from: usize) void {
    var i = from;
    while (i <= len) : (i += 1) {
        if (i == len or buf[i] == '\\') {
            const save = buf[i];
            buf[i] = 0;
            _ = CreateDirectoryW(buf[0..i :0], null);
            buf[i] = save;
        }
    }
}

/// 路径里哪一段是压缩包：返回压缩包文件路径的长度（`C:\a\b.zip\c` → `C:\a\b.zip` 的长度）。
/// 只有压缩包扩展名（.zip、.tar、.tar.gz 等，见 filetype.archiveExtLen）结尾、而且确实是文件的那一段才算。
pub fn splitPath(path: []const u16) ?usize {
    var i: usize = 0;
    while (i < path.len) : (i += 1) {
        const end = if (std.mem.indexOfScalarPos(u16, path, i, '\\')) |s| s else path.len;
        const seg_end = end;
        if (seg_end >= 4 and core.filetype.isArchive(path[0..seg_end])) {
            var zb: [core.path.max_len + 1]u16 = undefined;
            if (seg_end < zb.len) {
                @memcpy(zb[0..seg_end], path[0..seg_end]);
                zb[seg_end] = 0;
                const attrs = win32.GetFileAttributesW(zb[0..seg_end :0]);
                if (attrs != win32.INVALID_FILE_ATTRIBUTES and attrs & win32.FILE_ATTRIBUTE_DIRECTORY == 0) return seg_end;
            }
        }
        i = end;
    }
    return null;
}
