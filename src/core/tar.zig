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
            const window = try gpa.alloc(u8, std.compress.flate.max_window_len);
            defer gpa.free(window);
            var d: std.compress.flate.Decompress = .init(&in, .gzip, window);
            break :blk readAll(gpa, &d.reader, limit);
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
    try t.expect(detect("not a tar") == null);
}

test "xz 走自己的解码器" {
    const gpa = std.testing.allocator;
    const out = try decompress(gpa, .xz, @embedFile("testdata/plain.xz"), 1 << 30, 4);
    defer gpa.free(out);
    try std.testing.expectEqualSlices(u8, @embedFile("testdata/lzma_plain.bin"), out);
}
