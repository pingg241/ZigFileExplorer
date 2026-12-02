//! 写 7z 压缩包的头（“压缩为 7z”）。数据部分是一个 LZMA2 流（core/lzmaenc.zig），所有非空文件按顺序
//! 首尾相接放在一个“文件夹”里（固实压缩，7-Zip 默认也是这样），头紧跟在压缩数据后面，不压缩。
//!
//! 格式按 7-Zip 的 DOC/7zFormat.txt（读的一侧在 core/sevenzip.zig，测试里用它把写出来的读回去）：
//!   签名头 32 字节：'7z' BC AF 27 1C、版本 0 4、后面 20 字节的 CRC、下一个头的偏移（从签名头末尾算）、
//!   大小和 CRC；
//!   头：kHeader、kMainStreamsInfo（PackInfo、UnPackInfo 一个文件夹一个 LZMA2 编码器、SubStreamsInfo
//!   每个文件的大小和 CRC）、kFilesInfo（空流 / 空文件位、名字 UTF-16LE、修改时间、Windows 属性）、kEnd。
//! 路径分隔符用“/”（py7zr 的格式说明：“Path separator SHALL be normalized as '/'”）。

const std = @import("std");
const crc32 = @import("crc32.zig");

pub const Entry = struct {
    /// UTF-16，“/”分隔，不以“/”结尾
    name: []const u16,
    dir: bool,
    size: u64 = 0,
    /// 数据的 CRC32（size > 0 时用）
    crc: u32 = 0,
    /// FILETIME
    mtime: u64,
    /// Windows 文件属性
    attrs: u32,
};

const id = struct {
    const end = 0x00;
    const header = 0x01;
    const main_streams = 0x04;
    const files_info = 0x05;
    const pack_info = 0x06;
    const unpack_info = 0x07;
    const substreams_info = 0x08;
    const size = 0x09;
    const crc = 0x0A;
    const folder = 0x0B;
    const coders_unpack_size = 0x0C;
    const num_unpack_stream = 0x0D;
    const empty_stream = 0x0E;
    const empty_file = 0x0F;
    const name = 0x11;
    const mtime = 0x14;
    const win_attributes = 0x15;
};

const lzma2_id: u8 = 0x21;

/// 7z 的变长数：第一个字节开头有几个 1 就跟几个字节（小端），第一个字节剩下的位是最高的那几位。
pub fn writeNumber(gpa: std.mem.Allocator, out: *std.ArrayList(u8), v: u64) !void {
    var n: u4 = 0; // 后面跟几个字节
    while (n < 8) : (n += 1) {
        // n 个字节加第一个字节里剩下的 7 - n 位
        const bits: u7 = @as(u7, n) * 8 + (7 - @as(u7, n));
        if (bits >= 64 or v < (@as(u64, 1) << @intCast(bits))) break;
    }
    if (n == 8) {
        try out.append(gpa, 0xFF);
    } else {
        const ones: u8 = @truncate(@as(u16, 0xFF00) >> @intCast(n)); // n 个 1
        const high: u8 = if (n == 0) @truncate(v) else @truncate(v >> @intCast(@as(u7, n) * 8));
        try out.append(gpa, ones | high);
    }
    var k: u4 = 0;
    while (k < n) : (k += 1) try out.append(gpa, @truncate(v >> @intCast(@as(u7, k) * 8)));
}

fn bitVector(gpa: std.mem.Allocator, out: *std.ArrayList(u8), bits: []const bool) !void {
    var cur: u8 = 0;
    for (bits, 0..) |b, i| {
        if (b) cur |= @as(u8, 0x80) >> @intCast(i % 8);
        if (i % 8 == 7) {
            try out.append(gpa, cur);
            cur = 0;
        }
    }
    if (bits.len % 8 != 0) try out.append(gpa, cur);
}

/// 写出头（不含签名头）。`packed_size`：LZMA2 流的字节数（没有非空文件时为 0，不写流信息）。
pub fn writeHeader(gpa: std.mem.Allocator, out: *std.ArrayList(u8), entries: []const Entry, packed_size: u64, dict_prop: u8) !void {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    var n_streams: u64 = 0;
    var unpack: u64 = 0;
    for (entries) |e| {
        if (e.dir or e.size == 0) continue;
        n_streams += 1;
        unpack += e.size;
    }

    try out.append(gpa, id.header);
    if (n_streams > 0) {
        try out.append(gpa, id.main_streams);
        // PackInfo
        try out.append(gpa, id.pack_info);
        try writeNumber(gpa, out, 0); // PackPos
        try writeNumber(gpa, out, 1); // NumPackStreams
        try out.append(gpa, id.size);
        try writeNumber(gpa, out, packed_size);
        try out.append(gpa, id.end);
        // UnPackInfo：一个文件夹，一个简单编码器（LZMA2，属性 1 字节）
        try out.append(gpa, id.unpack_info);
        try out.append(gpa, id.folder);
        try writeNumber(gpa, out, 1); // NumFolders
        try out.append(gpa, 0); // External
        try writeNumber(gpa, out, 1); // NumCoders
        try out.append(gpa, 0x20 | 1); // 有属性，ID 长 1 字节
        try out.append(gpa, lzma2_id);
        try writeNumber(gpa, out, 1);
        try out.append(gpa, dict_prop);
        try out.append(gpa, id.coders_unpack_size);
        try writeNumber(gpa, out, unpack);
        try out.append(gpa, id.end);
        // SubStreamsInfo：每个非空文件一个子流
        try out.append(gpa, id.substreams_info);
        try out.append(gpa, id.num_unpack_stream);
        try writeNumber(gpa, out, n_streams);
        if (n_streams > 1) {
            try out.append(gpa, id.size);
            var left = n_streams;
            for (entries) |e| {
                if (e.dir or e.size == 0) continue;
                left -= 1;
                if (left == 0) break; // 最后一个的大小不写（总数减前面的）
                try writeNumber(gpa, out, e.size);
            }
        }
        try out.append(gpa, id.crc);
        try out.append(gpa, 1); // 全都有
        for (entries) |e| {
            if (e.dir or e.size == 0) continue;
            var b: [4]u8 = undefined;
            std.mem.writeInt(u32, &b, e.crc, .little);
            try out.appendSlice(gpa, &b);
        }
        try out.append(gpa, id.end);
        try out.append(gpa, id.end); // MainStreamsInfo 结束
    }

    // FilesInfo
    try out.append(gpa, id.files_info);
    try writeNumber(gpa, out, entries.len);
    const empty = try a.alloc(bool, entries.len);
    var empty_files: std.ArrayList(bool) = .empty;
    var any_empty = false;
    var any_empty_file = false;
    for (entries, empty) |e, *em| {
        em.* = e.dir or e.size == 0;
        if (em.*) {
            any_empty = true;
            try empty_files.append(a, !e.dir);
            if (!e.dir) any_empty_file = true;
        }
    }
    var prop: std.ArrayList(u8) = .empty;
    if (any_empty) {
        prop.clearRetainingCapacity();
        try bitVector(a, &prop, empty);
        try out.append(gpa, id.empty_stream);
        try writeNumber(gpa, out, prop.items.len);
        try out.appendSlice(gpa, prop.items);
        if (any_empty_file) {
            prop.clearRetainingCapacity();
            try bitVector(a, &prop, empty_files.items);
            try out.append(gpa, id.empty_file);
            try writeNumber(gpa, out, prop.items.len);
            try out.appendSlice(gpa, prop.items);
        }
    }
    // 名字
    prop.clearRetainingCapacity();
    try prop.append(a, 0); // External
    for (entries) |e| {
        for (e.name) |c| {
            var b: [2]u8 = undefined;
            std.mem.writeInt(u16, &b, c, .little);
            try prop.appendSlice(a, &b);
        }
        try prop.appendSlice(a, &.{ 0, 0 });
    }
    try out.append(gpa, id.name);
    try writeNumber(gpa, out, prop.items.len);
    try out.appendSlice(gpa, prop.items);
    // 修改时间
    try out.append(gpa, id.mtime);
    try writeNumber(gpa, out, 2 + 8 * entries.len);
    try out.appendSlice(gpa, &.{ 1, 0 }); // 全都有、External = 0
    for (entries) |e| {
        var b: [8]u8 = undefined;
        std.mem.writeInt(u64, &b, e.mtime, .little);
        try out.appendSlice(gpa, &b);
    }
    // 属性
    try out.append(gpa, id.win_attributes);
    try writeNumber(gpa, out, 2 + 4 * entries.len);
    try out.appendSlice(gpa, &.{ 1, 0 });
    for (entries) |e| {
        var b: [4]u8 = undefined;
        std.mem.writeInt(u32, &b, e.attrs | (if (e.dir) @as(u32, 0x10) else 0), .little); // FILE_ATTRIBUTE_DIRECTORY
        try out.appendSlice(gpa, &b);
    }
    try out.append(gpa, id.end); // FilesInfo
    try out.append(gpa, id.end); // Header
}

/// 签名头：`next_off` 是头相对签名头末尾（第 32 字节）的偏移。
pub fn signatureHeader(next_off: u64, hdr: []const u8) [32]u8 {
    var s: [32]u8 = undefined;
    @memcpy(s[0..6], &[_]u8{ '7', 'z', 0xBC, 0xAF, 0x27, 0x1C });
    s[6] = 0;
    s[7] = 4;
    std.mem.writeInt(u64, s[12..20], next_off, .little);
    std.mem.writeInt(u64, s[20..28], hdr.len, .little);
    std.mem.writeInt(u32, s[28..32], crc32.Crc32.hash(hdr), .little);
    std.mem.writeInt(u32, s[8..12], crc32.Crc32.hash(s[12..32]), .little);
    return s;
}

// ---------------------------------------------------------------- tests

const t = std.testing;
const sevenzip = @import("sevenzip.zig");
const lzmaenc = @import("lzmaenc.zig");
const L = std.unicode.utf8ToUtf16LeStringLiteral;

test "writeNumber 和读的一侧一致" {
    const gpa = t.allocator;
    const vals = [_]u64{ 0, 1, 0x7F, 0x80, 0x3FFF, 0x4000, 0x1F_FFFF, 0x20_0000, 0xFFFF_FFFF, 1 << 48, (1 << 56) - 1, 1 << 56, std.math.maxInt(u64) };
    for (vals) |v| {
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(gpa);
        try writeNumber(gpa, &out, v);
        // 借读的一侧解一遍：拼一个只有 kHeader + FilesInfo 的头太麻烦，直接按规则解
        const first = out.items[0];
        var mask: u8 = 0x80;
        var got: u64 = 0;
        var i: u6 = 0;
        while (i < 8) : (i += 1) {
            if (first & mask == 0) {
                got |= @as(u64, first & (mask -% 1)) << (i * 8);
                break;
            }
            got |= @as(u64, out.items[1 + i]) << (i * 8);
            mask >>= 1;
        }
        try t.expectEqual(v, got);
        try t.expectEqual(@as(usize, i) + 1, out.items.len);
    }
    var one: std.ArrayList(u8) = .empty;
    defer one.deinit(gpa);
    try writeNumber(gpa, &one, 0x80);
    try t.expectEqualSlices(u8, &.{ 0x80, 0x80 }, one.items);
}

test "写 7z 再用自己的读的一侧读回来" {
    const gpa = t.allocator;
    var a_buf: std.ArrayList(u8) = .empty;
    defer a_buf.deinit(gpa);
    var b_buf: std.ArrayList(u8) = .empty;
    defer b_buf.deinit(gpa);
    for (0..50) |_| try a_buf.appendSlice(gpa, "hello hello hello 7z\n");
    for (0..30) |_| try b_buf.appendSlice(gpa, "第二个文件，中文内容。");
    const a_data = a_buf.items;
    const b_data = b_buf.items;
    var entries = [_]Entry{
        .{ .name = L("目录"), .dir = true, .mtime = 132000000000000000, .attrs = 0x10 },
        .{ .name = L("目录/a.txt"), .dir = false, .size = a_data.len, .crc = crc32.Crc32.hash(a_data), .mtime = 132000000000000001, .attrs = 0x20 },
        .{ .name = L("空.txt"), .dir = false, .size = 0, .mtime = 132000000000000002, .attrs = 0x20 },
        .{ .name = L("b.txt"), .dir = false, .size = b_data.len, .crc = crc32.Crc32.hash(b_data), .mtime = 132000000000000003, .attrs = 0x21 },
    };
    var stream: std.ArrayList(u8) = .empty;
    defer stream.deinit(gpa);
    var enc = try lzmaenc.Encoder.init(gpa, .{ .window_log = 16 });
    defer enc.deinit(gpa);
    try enc.encodeBlock(gpa, a_data, &stream);
    try enc.encodeBlock(gpa, b_data, &stream); // 两块（第二块重置字典）
    try stream.append(gpa, 0);
    const prop = lzmaenc.dictProp(1 << 16);

    var hdr: std.ArrayList(u8) = .empty;
    defer hdr.deinit(gpa);
    try writeHeader(gpa, &hdr, &entries, stream.items.len, prop);
    var file: std.ArrayList(u8) = .empty;
    defer file.deinit(gpa);
    try file.appendSlice(gpa, &signatureHeader(stream.items.len, hdr.items));
    try file.appendSlice(gpa, stream.items);
    try file.appendSlice(gpa, hdr.items);

    var db = try sevenzip.open(gpa, file.items);
    defer db.deinit();
    try t.expectEqual(@as(usize, 4), db.files.len);
    try t.expect(db.files[0].dir);
    try t.expectEqualSlices(u16, L("目录"), db.files[0].name);
    try t.expectEqualSlices(u16, L("目录/a.txt"), db.files[1].name);
    try t.expect(!db.files[2].dir);
    try t.expectEqual(@as(u64, 0), db.files[2].size);
    try t.expectEqual(@as(u64, 132000000000000003), db.files[3].mtime);
    try t.expectEqual(@as(?u32, 0x21), db.files[3].attrs);
    try t.expectEqual(@as(usize, 1), db.folders.len);
    const out = try gpa.alloc(u8, @intCast(db.folders[0].unpackSize()));
    defer gpa.free(out);
    try sevenzip.unpackFolder(gpa, file.items, db.packs, db.folders[0], out, 2);
    const f1 = db.files[1];
    try t.expectEqualStrings(a_data, out[@intCast(f1.off)..][0..@intCast(f1.size)]);
    try t.expectEqual(@as(?u32, crc32.Crc32.hash(a_data)), f1.crc);
    const f3 = db.files[3];
    try t.expectEqualStrings(b_data, out[@intCast(f3.off)..][0..@intCast(f3.size)]);

    // 只有文件夹和空文件：没有流信息
    var hdr2: std.ArrayList(u8) = .empty;
    defer hdr2.deinit(gpa);
    try writeHeader(gpa, &hdr2, &[_]Entry{ entries[0], entries[2] }, 0, prop);
    var file2: std.ArrayList(u8) = .empty;
    defer file2.deinit(gpa);
    try file2.appendSlice(gpa, &signatureHeader(0, hdr2.items));
    try file2.appendSlice(gpa, hdr2.items);
    var db2 = try sevenzip.open(gpa, file2.items);
    defer db2.deinit();
    try t.expectEqual(@as(usize, 2), db2.files.len);
    try t.expect(db2.files[0].dir and !db2.files[1].dir);
}
