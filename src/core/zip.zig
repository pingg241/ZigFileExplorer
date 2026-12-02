//! ZIP 读取：直接在内存（映射进来的整个文件）上解析中央目录，列条目不用解压任何东西；
//! 解压单个条目用标准库的 flate（store / deflate 两种方法，覆盖绝大多数 zip）。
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
const flate = std.compress.flate;

pub const Error = error{ NotZip, Truncated, Unsupported, Encrypted, BadData, CrcMismatch };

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
                0x7075 => if (!e.utf8 and d.len > 5 and d[0] == 1 and rd(u32, d, 1) == std.hash.Crc32.hash(e.name)) {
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

/// 把条目解压到 `out`，校验 CRC-32。最后会 flush `out`。
pub fn extract(bytes: []const u8, e: Entry, out: *std.Io.Writer) (Error || std.Io.Writer.Error)!void {
    if (e.encrypted) return error.Encrypted;
    const src = try data(bytes, e);
    var hbuf: [64 * 1024]u8 = undefined;
    var hw = out.hashed(std.hash.Crc32.init(), &hbuf);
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
