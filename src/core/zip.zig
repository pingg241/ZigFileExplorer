//! ZIP 读取：直接在内存（映射进来的整个文件）上解析中央目录，列条目不用解压任何东西；
//! 解压单个条目：store / deflate 两种方法（覆盖绝大多数 zip）；deflate 用自己的解码器（inflate.zig），
//! 特别大的条目退回标准库的流式 flate。
//! 每个条目的数据互不依赖，所以调用方可以多线程并行解压（资源管理器的 zip 文件夹是一个一个来的）。
//!
//! 格式依据 PKWARE APPNOTE.TXT（https://pkwaredownloads.blob.core.windows.net/pem/APPNOTE.txt）：
//!   * 4.3.16 中央目录结束记录（EOCD），4.3.14 / 4.3.15 ZIP64 结束记录和定位器；
//!   * 4.3.12 中央目录文件头，4.3.7 本地文件头；
//!   * 4.5.3 ZIP64 扩展字段（0x0001）：只有对应的 32 位字段是 0xFFFFFFFF 时才出现，顺序固定；
//!   * 4.5.5 NTFS 扩展字段（0x000a）：属性 1 里依次是修改、访问、创建时间（FILETIME）；
//!   * 4.6.9 Info-ZIP Unicode 路径（0x7075）：版本 1、原名字的 CRC-32、UTF-8 名字；
//!   * APPNOTE 4.6 列出的 Info-ZIP 扩展时间戳（0x5455）：标志字节后跟 Unix 秒数（UTC）；
//!   * 通用标志第 11 位：名字是 UTF-8；否则按 OEM 代码页（中文 Windows 上是 GBK，由调用方转码）。

const std = @import("std");
const crc32 = @import("crc32.zig");
const inflate = @import("inflate.zig");
const flate = std.compress.flate;

pub const Error = error{ NotZip, Truncated, Unsupported, Encrypted, BadData, CrcMismatch, OutOfMemory };

pub const Entry = struct {
    /// 名字的原始字节（UTF-8 或 OEM 代码页，看 `utf8`），用 `/` 分隔
    name: []const u8,
    utf8: bool,
    method: u16,
    encrypted: bool,
    crc: u32,
    csize: u64,
    size: u64,
    local: u64,
    /// MS-DOS 日期（高 16 位）和时间（低 16 位），本地时间
    dos: u32,
    /// 扩展字段里的修改时间（FILETIME，UTC）；没有时用 `dos`
    mtime: ?i64,
    external: u32,
    host: u8,

    pub fn isDir(e: Entry) bool {
        if (e.name.len > 0 and (e.name[e.name.len - 1] == '/' or e.name[e.name.len - 1] == '\\')) return true;
        // MS-DOS（0）、NTFS（10）、VFAT（14）主机：外部属性低字节就是 FILE_ATTRIBUTE_*
        return dosHost(e.host) and e.external & 0x10 != 0;
    }

    /// Windows 文件属性（只取只读、隐藏、系统、存档、目录）。
    pub fn winAttrs(e: Entry) u32 {
        var a: u32 = if (dosHost(e.host)) e.external & 0x37 else 0;
        if (e.isDir()) a |= 0x10;
        return a;
    }
};

fn dosHost(h: u8) bool {
    return h == 0 or h == 10 or h == 14;
}

fn rd(comptime T: type, b: []const u8, at: usize) T {
    return std.mem.readInt(T, b[at..][0..@sizeOf(T)], .little);
}

pub const Archive = struct {
    bytes: []const u8,
    cd: []const u8,
    count: u64,

    pub fn open(bytes: []const u8) Error!Archive {
        if (bytes.len < 22) return error.NotZip;
        // EOCD 在最后 22 + 最多 65535 字节注释里，从后往前找签名
        const lo = bytes.len -| (22 + 0xFFFF);
        var i = bytes.len - 22;
        const eocd = while (true) : (i -= 1) {
            if (bytes[i] == 'P' and bytes[i + 1] == 'K' and bytes[i + 2] == 5 and bytes[i + 3] == 6 and
                i + 22 + rd(u16, bytes, i + 20) <= bytes.len) break i;
            if (i == lo) return error.NotZip;
        };
        var count: u64 = rd(u16, bytes, eocd + 10);
        var cd_size: u64 = rd(u32, bytes, eocd + 12);
        var cd_off: u64 = rd(u32, bytes, eocd + 16);
        if (count == 0xFFFF or cd_size == 0xFFFFFFFF or cd_off == 0xFFFFFFFF) {
            // ZIP64：定位器紧挨在 EOCD 前面
            if (eocd < 20 or !std.mem.eql(u8, bytes[eocd - 20 ..][0..4], &.{ 'P', 'K', 6, 7 })) return error.Truncated;
            const r64 = rd(u64, bytes, eocd - 20 + 8);
            if (r64 + 56 > bytes.len or !std.mem.eql(u8, bytes[@intCast(r64)..][0..4], &.{ 'P', 'K', 6, 6 })) return error.Truncated;
            const o: usize = @intCast(r64);
            count = rd(u64, bytes, o + 32);
            cd_size = rd(u64, bytes, o + 40);
            cd_off = rd(u64, bytes, o + 48);
        }
        if (cd_off + cd_size > bytes.len) return error.Truncated;
        return .{ .bytes = bytes, .cd = bytes[@intCast(cd_off)..][0..@intCast(cd_size)], .count = count };
    }

    pub fn iterator(a: *const Archive) Iterator {
        return .{ .cd = a.cd };
    }
};

pub const Iterator = struct {
    cd: []const u8,
    at: usize = 0,

    pub fn next(it: *Iterator) Error!?Entry {
        const b = it.cd;
        if (it.at + 46 > b.len) return null;
        if (!std.mem.eql(u8, b[it.at..][0..4], &.{ 'P', 'K', 1, 2 })) return error.BadData;
        const h = it.at;
        const name_len = rd(u16, b, h + 28);
        const extra_len = rd(u16, b, h + 30);
        const comment_len = rd(u16, b, h + 32);
        const end = h + 46 + @as(usize, name_len) + extra_len + comment_len;
        if (end > b.len) return error.Truncated;
        it.at = end;
        const flags = rd(u16, b, h + 8);
        var e: Entry = .{
            .name = b[h + 46 ..][0..name_len],
            .utf8 = flags & (1 << 11) != 0,
            .method = rd(u16, b, h + 10),
            .encrypted = flags & 1 != 0,
            .crc = rd(u32, b, h + 16),
            .csize = rd(u32, b, h + 20),
            .size = rd(u32, b, h + 24),
            .local = rd(u32, b, h + 42),
            .dos = @as(u32, rd(u16, b, h + 14)) << 16 | rd(u16, b, h + 12),
            .mtime = null,
            .external = rd(u32, b, h + 38),
            .host = b[h + 5],
        };
        const extra = b[h + 46 + name_len ..][0..extra_len];
        var x: usize = 0;
        while (x + 4 <= extra.len) {
            const id = rd(u16, extra, x);
            const len = rd(u16, extra, x + 2);
            if (x + 4 + len > extra.len) break;
            const d = extra[x + 4 ..][0..len];
            x += 4 + len;
            switch (id) {
                0x0001 => {
                    var o: usize = 0;
                    if (e.size == 0xFFFFFFFF and o + 8 <= d.len) {
                        e.size = rd(u64, d, o);
                        o += 8;
                    }
                    if (e.csize == 0xFFFFFFFF and o + 8 <= d.len) {
                        e.csize = rd(u64, d, o);
                        o += 8;
                    }
                    if (e.local == 0xFFFFFFFF and o + 8 <= d.len) e.local = rd(u64, d, o);
                },
                0x000a => {
                    // 4 字节保留，然后是若干 (tag, size, data)；tag 1 = 三个 FILETIME
                    var o: usize = 4;
                    while (o + 4 <= d.len) {
                        const tag = rd(u16, d, o);
                        const sz = rd(u16, d, o + 2);
                        if (o + 4 + sz > d.len) break;
                        if (tag == 1 and sz >= 8) e.mtime = rd(i64, d, o + 4);
                        o += 4 + sz;
                    }
                },
                0x5455 => if (e.mtime == null and d.len >= 5 and d[0] & 1 != 0) {
                    const unix: i64 = rd(i32, d, 1);
                    e.mtime = (unix + 11644473600) * 10_000_000;
                },
                0x7075 => if (!e.utf8 and d.len > 5 and d[0] == 1 and rd(u32, d, 1) == crc32.Crc32.hash(e.name)) {
                    e.name = d[5..];
                    e.utf8 = true;
                },
                else => {},
            }
        }
        return e;
    }
};

/// 条目的压缩数据（跳过本地文件头）。
pub fn data(bytes: []const u8, e: Entry) Error![]const u8 {
    if (e.local + 30 > bytes.len) return error.Truncated;
    const o: usize = @intCast(e.local);
    if (!std.mem.eql(u8, bytes[o..][0..4], &.{ 'P', 'K', 3, 4 })) return error.BadData;
    const start = o + 30 + @as(usize, rd(u16, bytes, o + 26)) + rd(u16, bytes, o + 28);
    if (start + e.csize > bytes.len) return error.Truncated;
    return bytes[start..][0..@intCast(e.csize)];
}

/// 解 deflate 条目用的可复用内存（每个线程一份）：解码表（约 88 KiB）和整条输出缓冲。
pub const Scratch = struct {
    gpa: std.mem.Allocator,
    d: ?*inflate.Decoder = null,
    buf: []u8 = &.{},

    pub fn deinit(s: *Scratch) void {
        if (s.d) |d| s.gpa.destroy(d);
        s.gpa.free(s.buf);
        s.* = undefined;
    }
};

/// 条目比这大就不整条解到内存，改用标准库的流式解码（64 KiB 窗口）。
pub const whole_max: u64 = 256 << 20;

/// 把条目解压到 `out`，校验 CRC-32。最后会 flush `out`。
pub fn extract(bytes: []const u8, e: Entry, out: *std.Io.Writer) (Error || std.Io.Writer.Error)!void {
    var s: Scratch = .{ .gpa = std.heap.page_allocator };
    defer s.deinit();
    return extractWith(bytes, e, out, &s);
}

/// 同 `extract`，deflate 条目用 `s` 里的内存（解很多条目时省得每次分配）。
pub fn extractWith(bytes: []const u8, e: Entry, out: *std.Io.Writer, s: *Scratch) (Error || std.Io.Writer.Error)!void {
    if (e.encrypted) return error.Encrypted;
    const src = try data(bytes, e);
    if (e.method == 8 and e.size <= whole_max) {
        // 大小事先知道（中央目录），整条解进一块内存：输出就是字典，走 inflate.zig 的快路径
        const size: usize = @intCast(e.size);
        if (s.buf.len < size) {
            s.gpa.free(s.buf);
            s.buf = &.{};
            s.buf = s.gpa.alloc(u8, @max(size, 64 * 1024)) catch return error.OutOfMemory;
        }
        const d = s.d orelse blk: {
            const d = s.gpa.create(inflate.Decoder) catch return error.OutOfMemory;
            d.fixed_built = false;
            s.d = d;
            break :blk d;
        };
        var o: inflate.Out = .{ .buf = s.buf, .limit = size };
        _ = inflate.inflateWith(d, &o, src) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.BadData, error.TooBig => error.BadData,
        };
        if (o.len != size) return error.BadData;
        const got = s.buf[0..size];
        if (crc32.Crc32.hash(got) != e.crc) return error.CrcMismatch;
        try out.writeAll(got);
        try out.flush();
        return;
    }
    var hbuf: [64 * 1024]u8 = undefined;
    var hw = out.hashed(crc32.Crc32.init(), &hbuf);
    switch (e.method) {
        0 => {
            if (src.len != e.size) return error.BadData;
            try hw.writer.writeAll(src);
        },
        8 => {
            var in: std.Io.Reader = .fixed(src);
            var window: [flate.max_window_len]u8 = undefined;
            var d: flate.Decompress = .init(&in, .raw, &window);
            d.reader.streamExact64(&hw.writer, e.size) catch |err| switch (err) {
                error.WriteFailed => return error.WriteFailed,
                error.ReadFailed, error.EndOfStream => return error.BadData,
            };
        },
        else => return error.Unsupported,
    }
    try hw.writer.flush();
    try out.flush();
    if (hw.hasher.final() != e.crc) return error.CrcMismatch;
}

/// 名字规范化：`\` 换成 `/`，去掉开头的 `/` 和 `./`，以及末尾的 `/`。
/// 含 `..` 段的名字返回 null（不安全，解压时跳过——防“zip slip”）。
pub fn cleanName(name: []const u8) ?[]const u8 {
    var n = name;
    while (n.len > 0 and (n[0] == '/' or n[0] == '\\')) n = n[1..];
    while (n.len >= 2 and n[0] == '.' and (n[1] == '/' or n[1] == '\\')) n = n[2..];
    while (n.len > 0 and (n[n.len - 1] == '/' or n[n.len - 1] == '\\')) n = n[0 .. n.len - 1];
    var it = std.mem.tokenizeAny(u8, n, "/\\");
    while (it.next()) |seg| {
        if (std.mem.eql(u8, seg, "..")) return null;
        if (seg.len >= 2 and seg[1] == ':') return null; // C:foo
    }
    return n;
}

// ---------------------------------------------------------------- 写

/// 新建 zip 时一个条目的信息（写中央目录用）。
pub const NewEntry = struct {
    /// UTF-8，`/` 分隔；文件夹以 `/` 结尾
    name: []const u8,
    method: u16 = 8,
    /// MS-DOS 日期（高 16 位）和时间（低 16 位）
    dos: u32 = 0,
    crc: u32 = 0,
    csize: u64 = 0,
    size: u64 = 0,
    /// 本地文件头的偏移
    offset: u64 = 0,
    /// FILE_ATTRIBUTE_*（只读、隐藏、系统、目录、存档）
    attrs: u32 = 0,
    /// FILETIME（UTC）；非 0 时写 NTFS 扩展字段（4.5.5），解压时时间精确到 100 ns
    mtime: i64 = 0,
    /// 本地文件头里带 ZIP64 扩展字段（大小事先不知道、写完再回填的大文件）
    zip64_local: bool = false,
};

const ver_needed: u16 = 20; // 2.0：deflate、文件夹
const ver_zip64: u16 = 45; // 4.5：ZIP64
const max32: u64 = 0xFFFFFFFF;

/// 本地文件头的长度。
pub fn localHeaderLen(e: NewEntry) usize {
    return 30 + e.name.len + @as(usize, if (e.zip64_local) 20 else 0);
}

/// 写本地文件头（4.3.7）。名字总是 UTF-8（标志第 11 位）。`zip64_local` 时大小字段写 0xFFFFFFFF，
/// 真实大小放在 ZIP64 扩展字段里（4.5.3：本地头里的 ZIP64 字段两个大小都要有）。
pub fn writeLocalHeader(buf: []u8, e: NewEntry) []u8 {
    const n = localHeaderLen(e);
    const b = buf[0..n];
    std.mem.writeInt(u32, b[0..4], 0x04034b50, .little);
    std.mem.writeInt(u16, b[4..6], if (e.zip64_local) ver_zip64 else ver_needed, .little);
    std.mem.writeInt(u16, b[6..8], 1 << 11, .little);
    std.mem.writeInt(u16, b[8..10], e.method, .little);
    std.mem.writeInt(u16, b[10..12], @truncate(e.dos), .little);
    std.mem.writeInt(u16, b[12..14], @truncate(e.dos >> 16), .little);
    std.mem.writeInt(u32, b[14..18], e.crc, .little);
    std.mem.writeInt(u32, b[18..22], if (e.zip64_local) 0xFFFFFFFF else @intCast(e.csize), .little);
    std.mem.writeInt(u32, b[22..26], if (e.zip64_local) 0xFFFFFFFF else @intCast(e.size), .little);
    std.mem.writeInt(u16, b[26..28], @intCast(e.name.len), .little);
    std.mem.writeInt(u16, b[28..30], if (e.zip64_local) 20 else 0, .little);
    @memcpy(b[30..][0..e.name.len], e.name);
    if (e.zip64_local) {
        const x = b[30 + e.name.len ..];
        std.mem.writeInt(u16, x[0..2], 0x0001, .little);
        std.mem.writeInt(u16, x[2..4], 16, .little);
        std.mem.writeInt(u64, x[4..12], e.size, .little);
        std.mem.writeInt(u64, x[12..20], e.csize, .little);
    }
    return b;
}

/// 追加一条中央目录文件头（4.3.12）。超过 32 位的字段写 0xFFFFFFFF 并放进 ZIP64 扩展字段。
pub fn appendCentral(gpa: std.mem.Allocator, out: *std.ArrayList(u8), e: NewEntry) !void {
    const big_size = e.size >= max32;
    const big_csize = e.csize >= max32;
    const big_off = e.offset >= max32;
    const z64_len: u16 = 8 * (@as(u16, @intFromBool(big_size)) + @intFromBool(big_csize) + @intFromBool(big_off));
    const ntfs_len: u16 = if (e.mtime != 0) 36 else 0;
    const extra_len: u16 = (if (z64_len > 0) 4 + z64_len else 0) + ntfs_len;
    const zip64 = z64_len > 0 or e.zip64_local;
    const b = try out.addManyAsSlice(gpa, 46 + e.name.len + extra_len);
    std.mem.writeInt(u32, b[0..4], 0x02014b50, .little);
    // 创建者：高字节 0 = MS-DOS/FAT 兼容（外部属性按 FILE_ATTRIBUTE_* 解释）
    std.mem.writeInt(u16, b[4..6], if (zip64) ver_zip64 else ver_needed, .little);
    std.mem.writeInt(u16, b[6..8], if (zip64) ver_zip64 else ver_needed, .little);
    std.mem.writeInt(u16, b[8..10], 1 << 11, .little);
    std.mem.writeInt(u16, b[10..12], e.method, .little);
    std.mem.writeInt(u16, b[12..14], @truncate(e.dos), .little);
    std.mem.writeInt(u16, b[14..16], @truncate(e.dos >> 16), .little);
    std.mem.writeInt(u32, b[16..20], e.crc, .little);
    std.mem.writeInt(u32, b[20..24], @intCast(@min(e.csize, max32)), .little);
    std.mem.writeInt(u32, b[24..28], @intCast(@min(e.size, max32)), .little);
    std.mem.writeInt(u16, b[28..30], @intCast(e.name.len), .little);
    std.mem.writeInt(u16, b[30..32], extra_len, .little);
    std.mem.writeInt(u16, b[32..34], 0, .little); // 注释
    std.mem.writeInt(u16, b[34..36], 0, .little); // 起始磁盘
    std.mem.writeInt(u16, b[36..38], 0, .little); // 内部属性
    std.mem.writeInt(u32, b[38..42], e.attrs & 0x37, .little);
    std.mem.writeInt(u32, b[42..46], @intCast(@min(e.offset, max32)), .little);
    @memcpy(b[46..][0..e.name.len], e.name);
    var x = b[46 + e.name.len ..];
    if (z64_len > 0) {
        std.mem.writeInt(u16, x[0..2], 0x0001, .little);
        std.mem.writeInt(u16, x[2..4], z64_len, .little);
        var o: usize = 4;
        if (big_size) {
            std.mem.writeInt(u64, x[o..][0..8], e.size, .little);
            o += 8;
        }
        if (big_csize) {
            std.mem.writeInt(u64, x[o..][0..8], e.csize, .little);
            o += 8;
        }
        if (big_off) {
            std.mem.writeInt(u64, x[o..][0..8], e.offset, .little);
            o += 8;
        }
        x = x[o..];
    }
    if (ntfs_len > 0) {
        // 4.5.5：保留 4 字节，然后属性 1（大小 24）：修改、访问、创建时间
        std.mem.writeInt(u16, x[0..2], 0x000a, .little);
        std.mem.writeInt(u16, x[2..4], 32, .little);
        std.mem.writeInt(u32, x[4..8], 0, .little);
        std.mem.writeInt(u16, x[8..10], 1, .little);
        std.mem.writeInt(u16, x[10..12], 24, .little);
        std.mem.writeInt(i64, x[12..20], e.mtime, .little);
        std.mem.writeInt(i64, x[20..28], e.mtime, .little);
        std.mem.writeInt(i64, x[28..36], e.mtime, .little);
    }
}

/// 追加中央目录之后的结束记录：需要时先写 ZIP64 结束记录和定位器（4.3.14 / 4.3.15），再写 EOCD（4.3.16）。
/// `cd_offset` 是中央目录在文件里的偏移，`end_offset` 是这些结束记录开始的偏移（= cd_offset + cd_size）。
pub fn appendEnd(gpa: std.mem.Allocator, out: *std.ArrayList(u8), count: u64, cd_offset: u64, cd_size: u64) !void {
    const zip64 = count >= 0xFFFF or cd_offset >= max32 or cd_size >= max32;
    if (zip64) {
        const r64 = cd_offset + cd_size;
        const b = try out.addManyAsSlice(gpa, 56 + 20);
        std.mem.writeInt(u32, b[0..4], 0x06064b50, .little);
        std.mem.writeInt(u64, b[4..12], 44, .little); // 记录剩余长度
        std.mem.writeInt(u16, b[12..14], ver_zip64, .little);
        std.mem.writeInt(u16, b[14..16], ver_zip64, .little);
        std.mem.writeInt(u32, b[16..20], 0, .little);
        std.mem.writeInt(u32, b[20..24], 0, .little);
        std.mem.writeInt(u64, b[24..32], count, .little);
        std.mem.writeInt(u64, b[32..40], count, .little);
        std.mem.writeInt(u64, b[40..48], cd_size, .little);
        std.mem.writeInt(u64, b[48..56], cd_offset, .little);
        const l = b[56..];
        std.mem.writeInt(u32, l[0..4], 0x07064b50, .little);
        std.mem.writeInt(u32, l[4..8], 0, .little);
        std.mem.writeInt(u64, l[8..16], r64, .little);
        std.mem.writeInt(u32, l[16..20], 1, .little);
    }
    const b = try out.addManyAsSlice(gpa, 22);
    std.mem.writeInt(u32, b[0..4], 0x06054b50, .little);
    std.mem.writeInt(u16, b[4..6], 0, .little);
    std.mem.writeInt(u16, b[6..8], 0, .little);
    std.mem.writeInt(u16, b[8..10], @intCast(@min(count, 0xFFFF)), .little);
    std.mem.writeInt(u16, b[10..12], @intCast(@min(count, 0xFFFF)), .little);
    std.mem.writeInt(u32, b[12..16], @intCast(@min(cd_size, max32)), .little);
    std.mem.writeInt(u32, b[16..20], @intCast(@min(cd_offset, max32)), .little);
    std.mem.writeInt(u16, b[20..22], 0, .little);
}

/// 压缩一段内存里的数据（raw deflate）。`c` 很大（约 224 KiB），调用方分配一次反复用。
/// 压缩后不比原数据小时调用方应改用 store（方法 0）。`out` 的缓冲区要大于 8 字节（flate 的要求）。
pub fn deflate(c: *flate.Compress, window: []u8, src: []const u8, out: *std.Io.Writer, level: flate.Compress.Options) std.Io.Writer.Error!void {
    c.* = try flate.Compress.init(out, window, .raw, level);
    try c.writer.writeAll(src);
    try c.finish();
}

// ---------------------------------------------------------------- 测试

/// 用 Python 的 zipfile 模块生成：a.txt（deflate）、dir/b.bin（store）、dir/sub/、中文.txt（UTF-8 标志）
const sample = @embedFile("testdata/sample.zip");

test "列中央目录" {
    const a = try Archive.open(sample);
    var it = a.iterator();
    var names: [8][]const u8 = undefined;
    var n: usize = 0;
    while (try it.next()) |e| : (n += 1) names[n] = e.name;
    try std.testing.expectEqual(@as(usize, 4), n);
    try std.testing.expectEqualStrings("a.txt", names[0]);
    try std.testing.expectEqualStrings("dir/b.bin", names[1]);
    try std.testing.expectEqualStrings("dir/sub/", names[2]);
    try std.testing.expectEqualStrings("中文.txt", names[3]);
}

test "解压并校验 CRC" {
    const a = try Archive.open(sample);
    var it = a.iterator();
    var buf: [4096]u8 = undefined;
    const e0 = (try it.next()).?;
    try std.testing.expectEqual(@as(u16, 8), e0.method);
    var w: std.Io.Writer = .fixed(&buf);
    try extract(sample, e0, &w);
    try std.testing.expectEqual(@as(usize, 1000), w.end);
    for (w.buffered()) |c| try std.testing.expectEqual(@as(u8, 'x'), c);
    const e1 = (try it.next()).?;
    try std.testing.expectEqual(@as(u16, 0), e1.method);
    w = .fixed(&buf);
    try extract(sample, e1, &w);
    try std.testing.expectEqualSlices(u8, &.{ 0, 1, 2, 3, 4, 5, 6, 7 }, w.buffered());
    const e2 = (try it.next()).?;
    try std.testing.expect(e2.isDir());
    const e3 = (try it.next()).?;
    try std.testing.expect(e3.utf8);
    // 改一个字节：CRC 不对
    var bad: [sample.len]u8 = sample.*;
    const d = try data(&bad, e1);
    bad[@intFromPtr(d.ptr) - @intFromPtr(&bad)] ^= 1;
    w = .fixed(&buf);
    try std.testing.expectError(error.CrcMismatch, extract(&bad, e1, &w));
}

test "cleanName 挡住 zip slip" {
    try std.testing.expectEqualStrings("a/b", cleanName("/a/b/").?);
    try std.testing.expectEqualStrings("a", cleanName("./a").?);
    try std.testing.expect(cleanName("a/../../x") == null);
    try std.testing.expect(cleanName("C:/x") == null);
}

test "不是 zip" {
    try std.testing.expectError(error.NotZip, Archive.open("hello world, definitely not a zip file"));
}

test "写出的 zip 能读回来（deflate、store、文件夹、ZIP64 字段、NTFS 时间）" {
    const gpa = std.testing.allocator;
    var file: std.ArrayList(u8) = .empty;
    defer file.deinit(gpa);
    var cd: std.ArrayList(u8) = .empty;
    defer cd.deinit(gpa);
    const c = try gpa.create(flate.Compress);
    defer gpa.destroy(c);
    const window = try gpa.alloc(u8, flate.max_window_len);
    defer gpa.free(window);

    var text_buf: [34 * 40]u8 = undefined;
    for (0..40) |r| @memcpy(text_buf[r * 34 ..][0..34], "hello hello hello hello hello zip ");
    const text: []const u8 = &text_buf;
    const items = [_]struct { name: []const u8, data: []const u8, method: u16, z64: bool }{
        .{ .name = "a.txt", .data = text, .method = 8, .z64 = false },
        .{ .name = "目录/", .data = "", .method = 0, .z64 = false },
        .{ .name = "目录/b.bin", .data = &.{ 1, 2, 3 }, .method = 0, .z64 = false },
        .{ .name = "big.txt", .data = text, .method = 8, .z64 = true },
    };
    for (items, 0..) |it, k| {
        var comp: std.Io.Writer.Allocating = try .initCapacity(gpa, 4096);
        defer comp.deinit();
        if (it.method == 8) try deflate(c, window, it.data, &comp.writer, .default) else try comp.writer.writeAll(it.data);
        const e: NewEntry = .{
            .name = it.name,
            .method = it.method,
            .crc = crc32.Crc32.hash(it.data),
            .csize = comp.written().len,
            .size = it.data.len,
            .offset = file.items.len,
            .attrs = if (it.name[it.name.len - 1] == '/') 0x10 else 0x20,
            .mtime = @intCast(133_000_000_000_000_000 + k),
            .zip64_local = it.z64,
        };
        var hb: [128]u8 = undefined;
        try file.appendSlice(gpa, writeLocalHeader(&hb, e));
        try file.appendSlice(gpa, comp.written());
        try appendCentral(gpa, &cd, e);
    }
    const cd_off = file.items.len;
    try file.appendSlice(gpa, cd.items);
    try appendEnd(gpa, &file, items.len, cd_off, cd.items.len);

    const a = try Archive.open(file.items);
    try std.testing.expectEqual(@as(u64, items.len), a.count);
    var iter = a.iterator();
    var k: usize = 0;
    while (try iter.next()) |e| : (k += 1) {
        try std.testing.expectEqualStrings(items[k].name, e.name);
        try std.testing.expect(e.utf8);
        try std.testing.expectEqual(@as(?i64, @intCast(133_000_000_000_000_000 + k)), e.mtime);
        if (e.isDir()) continue;
        var out: std.Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        try extract(file.items, e, &out.writer);
        try std.testing.expectEqualSlices(u8, items[k].data, out.written());
    }
    try std.testing.expectEqual(items.len, k);
    try std.testing.expect(a.iterator().cd.len == cd.items.len);
}

test "ZIP64 结束记录：条目数超过 65535 时能读回来" {
    const gpa = std.testing.allocator;
    var file: std.ArrayList(u8) = .empty;
    defer file.deinit(gpa);
    try appendEnd(gpa, &file, 70000, 0, 0);
    const a = try Archive.open(file.items);
    try std.testing.expectEqual(@as(u64, 70000), a.count);
}
