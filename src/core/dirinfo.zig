//! 解析 NtQueryDirectoryFile(FileFullDirectoryInformation) 填充的缓冲区。
//!
//! 这一部分刻意写成纯函数（输入一段字节，输出追加到 entries.List），
//! 这样可以在 Linux 上用手工构造的缓冲区做单元测试，真正的系统调用在 platform/win/dirscan.zig。
//!
//! 选 FileFullDirectoryInformation（信息类 2）的原因：
//!   * 它带有显示需要的全部字段（时间、大小、属性），且**不含 8.3 短文件名**。
//!     FindFirstFileEx 的 FindExInfoBasic 正是为了跳过短文件名查询来提速（见 MS 文档 FINDEX_INFO_LEVELS）；
//!     而 FindFirstFileW 默认请求的是带短文件名的 FileBothDirectoryInformation。
//!   * 对重解析点，EaSize 字段里放的是重解析 tag，可以区分符号链接 / 联接 / 云文件占位符。

const std = @import("std");
const windows = std.os.windows;
const entries = @import("entries.zig");

/// 布局来自 ntifs.h（Zig 自带的 mingw-w64 头文件 ddk/ntifs.h:2955 与 MS 文档一致）。
pub const FILE_FULL_DIR_INFORMATION = extern struct {
    NextEntryOffset: u32,
    FileIndex: u32,
    CreationTime: i64,
    LastAccessTime: i64,
    LastWriteTime: i64,
    ChangeTime: i64,
    EndOfFile: i64,
    AllocationSize: i64,
    FileAttributes: windows.FILE.ATTRIBUTE,
    FileNameLength: u32,
    EaSize: u32,
    FileName: [1]u16,
};

comptime {
    // 与 C 头文件的布局逐字段核对，防止以后改动时悄悄出错。
    std.debug.assert(@offsetOf(FILE_FULL_DIR_INFORMATION, "EndOfFile") == 40);
    std.debug.assert(@offsetOf(FILE_FULL_DIR_INFORMATION, "FileAttributes") == 56);
    std.debug.assert(@offsetOf(FILE_FULL_DIR_INFORMATION, "FileNameLength") == 60);
    std.debug.assert(@offsetOf(FILE_FULL_DIR_INFORMATION, "EaSize") == 64);
    std.debug.assert(@offsetOf(FILE_FULL_DIR_INFORMATION, "FileName") == 68);
}

pub const info_class: windows.FILE.INFORMATION_CLASS = .FullDirectory;

pub const ParseError = error{ Corrupt, OutOfMemory };

/// 把 `buf`（一次 NtQueryDirectoryFile 返回的有效字节）里的所有条目追加到 `list`，跳过 `.` 和 `..`。
pub fn appendAll(list: *entries.List, gpa: std.mem.Allocator, buf: []const u8) ParseError!void {
    const name_off = @offsetOf(FILE_FULL_DIR_INFORMATION, "FileName");
    var off: usize = 0;
    while (true) {
        if (off + name_off > buf.len) return error.Corrupt;
        // align(1)：不信任缓冲区对齐（std 也做了同样的防御，见 Io/Threaded.zig dirReadWindows）。
        const info: *align(1) const FILE_FULL_DIR_INFORMATION = @ptrCast(buf[off..].ptr);
        const name_bytes = info.FileNameLength;
        if (name_bytes % 2 != 0 or off + name_off + name_bytes > buf.len) return error.Corrupt;
        const name_ptr: [*]align(1) const u16 = @ptrCast(buf[off + name_off ..].ptr);
        const name = name_ptr[0 .. name_bytes / 2];

        if (!isDotOrDotDot(name)) {
            const attrs = info.FileAttributes;
            try list.append(gpa, name, .{
                .attrs = attrs,
                .size = @bitCast(info.EndOfFile),
                .mtime = info.LastWriteTime,
                .reparse_tag = if (attrs.REPARSE_POINT) info.EaSize else 0,
            });
        }

        const next = info.NextEntryOffset;
        if (next == 0) return;
        if (next < name_off) return error.Corrupt;
        off += next;
    }
}

fn isDotOrDotDot(name: []align(1) const u16) bool {
    return switch (name.len) {
        1 => name[0] == '.',
        2 => name[0] == '.' and name[1] == '.',
        else => false,
    };
}

// ---------------------------------------------------------------- tests

const L = std.unicode.utf8ToUtf16LeStringLiteral;
const t = std.testing;

/// 按内核的规则（每条 8 字节对齐，最后一条 NextEntryOffset = 0）构造测试缓冲区。
fn buildBuffer(buf: []align(8) u8, items: []const struct { name: []const u16, attrs: windows.FILE.ATTRIBUTE, size: i64 }) []u8 {
    const name_off = @offsetOf(FILE_FULL_DIR_INFORMATION, "FileName");
    var off: usize = 0;
    var prev: ?*FILE_FULL_DIR_INFORMATION = null;
    for (items) |it| {
        const info: *FILE_FULL_DIR_INFORMATION = @ptrCast(@alignCast(buf[off..].ptr));
        info.* = std.mem.zeroes(FILE_FULL_DIR_INFORMATION);
        info.FileAttributes = it.attrs;
        info.EndOfFile = it.size;
        info.LastWriteTime = 132_000_000_000_000_000;
        info.FileNameLength = @intCast(it.name.len * 2);
        @memcpy(std.mem.sliceAsBytes(@as([*]u16, @ptrCast(@alignCast(buf[off + name_off ..].ptr)))[0..it.name.len]), std.mem.sliceAsBytes(it.name));
        const size = std.mem.alignForward(usize, name_off + it.name.len * 2, 8);
        if (prev) |p| p.NextEntryOffset = @intCast(@intFromPtr(info) - @intFromPtr(p));
        prev = info;
        off += size;
    }
    return buf[0..off];
}

test "解析多条目缓冲区并跳过 . 和 .." {
    var storage: [1024]u8 align(8) = undefined;
    const buf = buildBuffer(&storage, &.{
        .{ .name = L("."), .attrs = .{ .DIRECTORY = true }, .size = 0 },
        .{ .name = L(".."), .attrs = .{ .DIRECTORY = true }, .size = 0 },
        .{ .name = L("文档"), .attrs = .{ .DIRECTORY = true }, .size = 0 },
        .{ .name = L("报告.pdf"), .attrs = .{ .ARCHIVE = true }, .size = 12345 },
    });
    var list: entries.List = .{};
    defer list.deinit(t.allocator);
    try appendAll(&list, t.allocator, buf);
    try t.expectEqual(@as(usize, 2), list.len());
    try t.expectEqualSlices(u16, L("文档"), list.name(0));
    try t.expectEqualSlices(u16, L("报告.pdf"), list.name(1));
    try t.expectEqual(@as(u64, 12345), list.items.items(.size)[1]);
    try t.expect(list.items.items(.attrs)[0].DIRECTORY);
}

test "截断或损坏的缓冲区返回 Corrupt 而不是越界" {
    var storage: [256]u8 align(8) = undefined;
    const buf = buildBuffer(&storage, &.{.{ .name = L("abcdef"), .attrs = .{}, .size = 1 }});
    var list: entries.List = .{};
    defer list.deinit(t.allocator);
    try t.expectError(error.Corrupt, appendAll(&list, t.allocator, buf[0 .. buf.len - 8]));
    try t.expectError(error.Corrupt, appendAll(&list, t.allocator, buf[0..10]));
}
