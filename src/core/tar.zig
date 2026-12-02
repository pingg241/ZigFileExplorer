//! tar 包（.tar，以及 gzip / xz / zstd 压缩的 .tar.gz、.tgz、.tar.xz、.txz、.tar.zst、.tzst）当文件夹用。
//! Windows 11 的资源管理器也能打开这些（23H2 起，靠 libarchive）。
//!
//! 压缩的先整个解到内存：xz 用自己的解码器（xz.zig，多块并行），它不认的过滤器再退回标准库；
//! gzip / zstd 用 Zig 标准库（std.compress.flate / zstd）。之后和 .tar 一样：
//! 条目头交给 std.tar.Iterator 解析（ustar、GNU 长名字、PAX 路径都认），记下每个文件的数据在解开后的
//! 字节里的偏移，打开、解压都直接从那里切片，不用再走一遍流（所以解压文件也能多线程）。

const std = @import("std");
const zip = @import("zip.zig");
const xz = @import("xz.zig");

pub const Kind = enum { plain, gzip, xz, zstd };

/// 按开头的魔数判断（不看扩展名）：gzip `1F 8B`、xz `FD 37 7A 58 5A 00`、zstd `28 B5 2F FD`；
/// 都不是、第 257 字节起是 `ustar` 的是不压缩的 tar。都不是返回 null。
pub fn detect(bytes: []const u8) ?Kind {
    if (bytes.len >= 2 and bytes[0] == 0x1F and bytes[1] == 0x8B) return .gzip;
    if (bytes.len >= 6 and std.mem.eql(u8, bytes[0..6], &.{ 0xFD, '7', 'z', 'X', 'Z', 0x00 })) return .xz;
    if (bytes.len >= 4 and std.mem.eql(u8, bytes[0..4], &.{ 0x28, 0xB5, 0x2F, 0xFD })) return .zstd;
    if (bytes.len >= 262 and std.mem.eql(u8, bytes[257..262], "ustar")) return .plain;
    return null;
}

pub const DecompressError = error{ OutOfMemory, TooBig, BadData };

/// 解开整个压缩流（`limit` 字节封顶，超过返回 TooBig）。返回的内存用 `gpa` 释放。
/// `threads`：xz 多块（或 LZMA2 内有字典重置点）时最多用几个线程。
pub fn decompress(gpa: std.mem.Allocator, kind: Kind, bytes: []const u8, limit: usize, threads: usize) DecompressError![]u8 {
    var in: std.Io.Reader = .fixed(bytes);
    return switch (kind) {
        .plain => unreachable,
        .gzip => blk: {
            // 可能是几个 gzip 成员首尾相接（RFC 1952 第 2.2 节；zfe 自己多线程压的 tar.gz 就是这样）：
            // 一个成员解完，后面还是 1F 8B 就接着解
            const window = try gpa.alloc(u8, std.compress.flate.max_window_len);
            defer gpa.free(window);
            var out: std.ArrayList(u8) = .empty;
            errdefer out.deinit(gpa);
            while (true) {
                var d: std.compress.flate.Decompress = .init(&in, .gzip, window);
                const part = try readAll(gpa, &d.reader, limit - out.items.len);
                if (out.items.len == 0) {
                    out = .fromOwnedSlice(part); // 只有一个成员（最常见）：不再复制
                } else {
                    defer gpa.free(part);
                    try out.appendSlice(gpa, part);
                }
                const rest = in.buffered();
                if (rest.len < 2 or rest[0] != 0x1F or rest[1] != 0x8B) break;
            }
            break :blk out.toOwnedSlice(gpa);
        },
        .xz => blk: {
            if (xz.decompress(gpa, gpa, bytes, limit, threads)) |out| {
                break :blk out;
            } else |e| switch (e) {
                error.Unsupported => {},
                error.OutOfMemory => return error.OutOfMemory,
                error.TooBig => return error.TooBig,
                error.BadData => return error.BadData,
            }
            var d = std.compress.xz.Decompress.init(&in, gpa, &.{}) catch return error.BadData;
            defer d.deinit();
            break :blk readAll(gpa, &d.reader, limit);
        },
        .zstd => blk: {
            const window = try gpa.alloc(u8, std.compress.zstd.default_window_len + std.compress.zstd.block_size_max);
            defer gpa.free(window);
            var d: std.compress.zstd.Decompress = .init(&in, window, .{});
            break :blk readAll(gpa, &d.reader, limit);
        },
    };
}

fn readAll(gpa: std.mem.Allocator, r: *std.Io.Reader, limit: usize) DecompressError![]u8 {
    return r.allocRemaining(gpa, .limited(limit)) catch |e| switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        error.StreamTooLong => error.TooBig,
        error.ReadFailed => error.BadData,
    };
}

pub const Item = struct {
    /// 规范化的相对路径（`/` 分隔，见 zip.cleanName），指向调用方传进来的 `names` 缓冲区
    name: []const u8,
    dir: bool,
    size: u64,
    /// 数据在 tar 字节里的起始偏移
    off: usize,
    /// 修改时间：Unix 秒
    mtime: i64,
    mode: u32,
};

/// 逐条列出 tar 里的文件和文件夹（符号链接、设备文件等跳过；含 `..` 的不安全名字跳过）。
/// 名字复制进 `names`（`gpa` 分配），`Item.name` 在所有条目加完以后才稳定，所以先记偏移。
pub fn list(gpa: std.mem.Allocator, bytes: []const u8, items: *std.ArrayList(Item), names: *std.ArrayList(u8)) !void {
    var in: std.Io.Reader = .fixed(bytes);
    const name_buf = try gpa.alloc(u8, 2 * std.fs.max_path_bytes);
    defer gpa.free(name_buf);
    var it: std.tar.Iterator = .init(&in, .{
        .file_name_buffer = name_buf[0..std.fs.max_path_bytes],
        .link_name_buffer = name_buf[std.fs.max_path_bytes..],
    });
    var spans: std.ArrayList([2]usize) = .empty;
    defer spans.deinit(gpa);
    const first = items.items.len;
    while (try it.next()) |f| {
        if (f.kind == .sym_link) continue;
        const clean = zip.cleanName(f.name) orelse continue;
        if (clean.len == 0 or std.mem.eql(u8, clean, ".")) continue;
        const start = names.items.len;
        try names.appendSlice(gpa, clean);
        try spans.append(gpa, .{ start, names.items.len });
        try items.append(gpa, .{
            .name = &.{},
            .dir = f.kind == .directory,
            .size = if (f.kind == .directory) 0 else f.size,
            .off = in.seek,
            .mtime = headerMtime(&it.header_buffer),
            .mode = f.mode,
        });
        if (f.kind != .directory and f.size > bytes.len - in.seek) return error.UnexpectedEndOfStream;
    }
    for (items.items[first..], spans.items) |*e, s| e.name = names.items[s[0]..s[1]];
}

/// ustar 头里的 mtime（偏移 136，12 字节八进制，以空格或 0 结尾）。
fn headerMtime(h: *const [512]u8) i64 {
    const field = h[136..148];
    // GNU 的 base-256 扩展（首字节最高位为 1）：太大或负的时间，这里不关心
    if (field[0] & 0x80 != 0) return 0;
    var v: i64 = 0;
    for (field) |c| {
        if (c == ' ' and v == 0) continue;
        if (c < '0' or c > '7') break;
        v = v * 8 + (c - '0');
    }
    return v;
}

/// Unix 秒 → FILETIME（100 ns，自 1601 年起）。
pub fn unixToFiletime(secs: i64) i64 {
    if (secs <= 0) return 0;
    return secs * 10_000_000 + 116_444_736_000_000_000;
}

// ---------------------------------------------------------------- 写（新建 tar）
//
// 头格式按 POSIX pax（https://pubs.opengroup.org/onlinepubs/9699919799/utilities/pax.html）：
// 名字是 ASCII、不超过 100 字节、大小放得进 11 位八进制（< 8 GiB）时只写一个 ustar 块；
// 否则前面加一个 PAX 扩展头（typeflag 'x'），记录里的 path 是 UTF-8、size 是十进制。
// 中文名一定走 PAX：ustar 字段里的非 ASCII 字节，libarchive（tar.exe、资源管理器）在 Windows 上
// 会按当前代码页解释，中文名就乱了；PAX 的 path 规定是 UTF-8。

pub const block = 512;
const max_octal11: u64 = 0o77777777777;

fn roundUp(n: u64) u64 {
    return (n + block - 1) / block * block;
}

/// 数据占的字节数（按 512 补齐）。
pub fn paddedSize(size: u64) u64 {
    return roundUp(size);
}

fn needsPax(name: []const u8, size: u64) bool {
    if (name.len > 100 or size > max_octal11) return true;
    for (name) |c| if (c >= 0x80) return true;
    return false;
}

/// 一条 PAX 记录 "<长度> <键>=<值>\n" 的长度（长度里包含它自己的十进制位数）。
fn recordLen(key_len: usize, val_len: usize) usize {
    const rest = key_len + val_len + 3;
    var d: usize = 1;
    while (true) : (d += 1) {
        const total = rest + d;
        if (std.math.log10_int(total) + 1 == d) return total;
    }
}

fn decimalLen(v: u64) usize {
    return if (v == 0) 1 else std.math.log10_int(v) + 1;
}

fn paxDataLen(name: []const u8, size: u64) usize {
    var n = recordLen("path".len, name.len);
    if (size > max_octal11) n += recordLen("size".len, decimalLen(size));
    return n;
}

/// 一个条目的头（含 PAX 扩展头）一共多少字节。
pub fn headerLen(name: []const u8, size: u64) usize {
    if (!needsPax(name, size)) return block;
    return 2 * block + @as(usize, @intCast(roundUp(paxDataLen(name, size))));
}

pub const NewEntry = struct {
    /// UTF-8，`/` 分隔；文件夹以 `/` 结尾
    name: []const u8,
    size: u64 = 0,
    /// Unix 秒
    mtime: i64 = 0,
    mode: u32 = 0o644,
    dir: bool = false,
};

/// 把条目头写进 `out`（长度至少 `headerLen`），返回写了的部分。
pub fn writeHeader(out: []u8, e: NewEntry) []u8 {
    const len = headerLen(e.name, e.size);
    const h = out[0..len];
    @memset(h, 0);
    var at: usize = 0;
    if (needsPax(e.name, e.size)) {
        const data_len = paxDataLen(e.name, e.size);
        ustar(h[0..block], "././@PaxHeader", data_len, e.mtime, 0o644, 'x');
        var w: std.Io.Writer = .fixed(h[block..][0..data_len]);
        w.print("{d} path={s}\n", .{ recordLen(4, e.name.len), e.name }) catch unreachable;
        if (e.size > max_octal11) w.print("{d} size={d}\n", .{ recordLen(4, decimalLen(e.size)), e.size }) catch unreachable;
        at = block + @as(usize, @intCast(roundUp(data_len)));
    }
    // ustar 头里的名字：放得下的 ASCII 部分（真正的名字在 PAX 里）
    var fallback: [100]u8 = undefined;
    const n = @min(e.name.len, 100);
    for (fallback[0..n], e.name[0..n]) |*d, c| d.* = if (c < 0x80) c else '_';
    ustar(h[at..][0..block], fallback[0..n], if (e.size > max_octal11) 0 else e.size, e.mtime, e.mode, if (e.dir) '5' else '0');
    return h;
}

fn octal(field: []u8, v: u64) void {
    // 右对齐、前补 0，最后一个字节是 NUL
    var x = v;
    var i = field.len - 1;
    field[i] = 0;
    while (i > 0) {
        i -= 1;
        field[i] = '0' + @as(u8, @intCast(x & 7));
        x >>= 3;
    }
}

fn ustar(h: *[block]u8, name: []const u8, size: u64, mtime: i64, mode: u32, typeflag: u8) void {
    @memcpy(h[0..name.len], name);
    octal(h[100..108], mode);
    octal(h[108..116], 0); // uid
    octal(h[116..124], 0); // gid
    octal(h[124..136], size);
    octal(h[136..148], @intCast(@max(0, mtime)));
    h[156] = typeflag;
    @memcpy(h[257..263], "ustar\x00");
    @memcpy(h[263..265], "00");
    // 校验和：校验和字段按 8 个空格算，所有字节相加，写成 6 位八进制 + NUL + 空格
    @memset(h[148..156], ' ');
    var sum: u32 = 0;
    for (h) |c| sum += c;
    octal(h[148..155], sum);
    h[155] = ' ';
}

/// FILETIME（100 ns，自 1601 年起）→ Unix 秒。
pub fn filetimeToUnix(ft: i64) i64 {
    if (ft <= 116_444_736_000_000_000) return 0;
    return @divFloor(ft - 116_444_736_000_000_000, 10_000_000);
}

// ---------------------------------------------------------------- tests

const t = std.testing;

fn sampleTar(gpa: std.mem.Allocator) ![]u8 {
    var aw: std.Io.Writer.Allocating = .init(gpa);
    errdefer aw.deinit();
    var tw: std.tar.Writer = .{ .underlying_writer = &aw.writer };
    try tw.writeDir("pkg", .{ .mtime = 1_700_000_000 });
    try tw.writeFileBytes("pkg/a.txt", "hello", .{ .mtime = 1_700_000_100 });
    try tw.writeFileBytes("pkg/sub/b.txt", "world!", .{ .mtime = 1_700_000_200, .mode = 0o444 });
    try tw.writeLink("pkg/link", "a.txt", .{});
    try tw.writeFileBytes("../evil.txt", "x", .{});
    const long = "pkg/" ++ @as([150]u8, @splat('n')) ++ ".txt"; // 超过 ustar 的 100 字节名字
    try tw.writeFileBytes(long, "long", .{});
    try aw.writer.splatByteAll(0, 1024);
    return aw.toOwnedSlice();
}

test "list plain tar" {
    const gpa = t.allocator;
    const bytes = try sampleTar(gpa);
    defer gpa.free(bytes);
    try t.expectEqual(Kind.plain, detect(bytes).?);
    var items: std.ArrayList(Item) = .empty;
    defer items.deinit(gpa);
    var names: std.ArrayList(u8) = .empty;
    defer names.deinit(gpa);
    try list(gpa, bytes, &items, &names);
    try t.expectEqual(@as(usize, 4), items.items.len);
    try t.expectEqualStrings("pkg", items.items[0].name);
    try t.expect(items.items[0].dir);
    try t.expectEqualStrings("pkg/a.txt", items.items[1].name);
    try t.expectEqualStrings("hello", bytes[items.items[1].off..][0..items.items[1].size]);
    try t.expectEqual(@as(i64, 1_700_000_100), items.items[1].mtime);
    try t.expectEqualStrings("pkg/sub/b.txt", items.items[2].name);
    try t.expectEqualStrings("world!", bytes[items.items[2].off..][0..items.items[2].size]);
    try t.expectEqual(@as(u32, 0o444), items.items[2].mode);
    try t.expectEqual(@as(usize, 4 + 150 + 4), items.items[3].name.len);
    try t.expectEqualStrings("long", bytes[items.items[3].off..][0..items.items[3].size]);
}

test "gzip tar" {
    const gpa = t.allocator;
    const raw = try sampleTar(gpa);
    defer gpa.free(raw);
    var aw: std.Io.Writer.Allocating = try .initCapacity(gpa, 4096);
    defer aw.deinit();
    const window = try gpa.alloc(u8, std.compress.flate.max_window_len);
    defer gpa.free(window);
    var c = try std.compress.flate.Compress.init(&aw.writer, window, .gzip, .default);
    try c.writer.writeAll(raw);
    try c.finish();
    const gz = aw.written();
    try t.expectEqual(Kind.gzip, detect(gz).?);
    const out = try decompress(gpa, .gzip, gz, 1 << 20, 1);
    defer gpa.free(out);
    try t.expectEqualSlices(u8, raw, out);
    try t.expectError(error.TooBig, decompress(gpa, .gzip, gz, 100, 1));

    // 两个成员首尾相接：解出来是两段拼起来
    var two: std.ArrayList(u8) = .empty;
    defer two.deinit(gpa);
    try two.appendSlice(gpa, gz);
    try two.appendSlice(gpa, gz);
    const both = try decompress(gpa, .gzip, two.items, 1 << 20, 1);
    defer gpa.free(both);
    try t.expectEqual(2 * raw.len, both.len);
    try t.expectEqualSlices(u8, raw, both[raw.len..]);
    try t.expectError(error.TooBig, decompress(gpa, .gzip, two.items, raw.len + 10, 1));
    try t.expect(detect("not a tar") == null);
}

test "xz 走自己的解码器" {
    const gpa = std.testing.allocator;
    const out = try decompress(gpa, .xz, @embedFile("testdata/plain.xz"), 1 << 30, 4);
    defer gpa.free(out);
    try std.testing.expectEqualSlices(u8, @embedFile("testdata/lzma_plain.bin"), out);
}

test "写 tar 头：ASCII 短名一个块，中文名和长名走 PAX，std.tar 读回来一样" {
    const gpa = t.allocator;
    const long = "d/" ++ @as([180]u8, @splat('x')) ++ ".txt";
    const entries = [_]NewEntry{
        .{ .name = "d/", .dir = true, .mtime = 1_700_000_000, .mode = 0o755 },
        .{ .name = "d/a.txt", .size = 5, .mtime = 1_700_000_100 },
        .{ .name = "d/中文名.txt", .size = 3, .mtime = 1_700_000_200, .mode = 0o444 },
        .{ .name = long, .size = 0 },
    };
    const datas = [_][]const u8{ "", "hello", "abc", "" };
    try t.expectEqual(@as(usize, block), headerLen("d/a.txt", 5));
    try t.expect(headerLen("d/中文名.txt", 3) > block);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    var hb: [4096]u8 = undefined;
    for (entries, datas) |e, d| {
        try out.appendSlice(gpa, writeHeader(&hb, e));
        try out.appendSlice(gpa, d);
        try out.appendNTimes(gpa, 0, @intCast(paddedSize(d.len) - d.len));
    }
    try out.appendNTimes(gpa, 0, 1024);
    try t.expectEqual(@as(usize, 0), out.items.len % block);

    var items: std.ArrayList(Item) = .empty;
    defer items.deinit(gpa);
    var names: std.ArrayList(u8) = .empty;
    defer names.deinit(gpa);
    try list(gpa, out.items, &items, &names);
    try t.expectEqual(@as(usize, 4), items.items.len);
    try t.expectEqualStrings("d", items.items[0].name);
    try t.expect(items.items[0].dir);
    try t.expectEqualStrings("d/a.txt", items.items[1].name);
    try t.expectEqualStrings("hello", out.items[items.items[1].off..][0..5]);
    try t.expectEqual(@as(i64, 1_700_000_100), items.items[1].mtime);
    try t.expectEqualStrings("d/中文名.txt", items.items[2].name);
    try t.expectEqualStrings("abc", out.items[items.items[2].off..][0..3]);
    try t.expectEqual(@as(u32, 0o444), items.items[2].mode);
    try t.expectEqualStrings(long, items.items[3].name);
}

test "PAX 记录长度包含自己的位数" {
    // "7 a=bc\n" 一共 7 字节
    try t.expectEqual(@as(usize, 7), recordLen(1, 2));
    // 刚好跨过 10：长度 10 需要两位
    try t.expectEqual(@as(usize, 11), recordLen(1, 5)); // "11 a=bbbbb\n"
    try t.expectEqual(@as(i64, 1_700_000_000), filetimeToUnix(unixToFiletime(1_700_000_000)));
}
