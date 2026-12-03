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

/// 缓冲区里的一个条目（名字直接指向缓冲区，不复制）。
pub const Item = struct {
    name: []align(1) const u16,
    attrs: windows.FILE.ATTRIBUTE,
    size: u64,
    mtime: i64,
    ctime: i64 = 0,
    atime: i64 = 0,
    /// 重解析点的 tag（符号链接 / 联接 / 云占位符），普通条目为 0。
    reparse_tag: u32,
};

/// 逐个遍历一次 NtQueryDirectoryFile 返回的有效字节，跳过 `.` 和 `..`。
/// 浏览（appendAll）和快速删除（platform/win/fastdelete.zig）共用这一份边界检查。
pub const Iterator = struct {
    buf: []const u8,
    off: usize = 0,
    done: bool = false,

    pub fn init(buf: []const u8) Iterator {
        return .{ .buf = buf, .done = buf.len == 0 };
    }

    pub fn next(it: *Iterator) ParseError!?Item {
        const name_off = @offsetOf(FILE_FULL_DIR_INFORMATION, "FileName");
        while (!it.done) {
            const off = it.off;
            const buf = it.buf;
            if (off + name_off > buf.len) return error.Corrupt;
            // align(1)：不信任缓冲区对齐（std 也做了同样的防御，见 Io/Threaded.zig dirReadWindows）。
            const info: *align(1) const FILE_FULL_DIR_INFORMATION = @ptrCast(buf[off..].ptr);
            const name_bytes = info.FileNameLength;
            if (name_bytes % 2 != 0 or off + name_off + name_bytes > buf.len) return error.Corrupt;
            const name_ptr: [*]align(1) const u16 = @ptrCast(buf[off + name_off ..].ptr);
            const name = name_ptr[0 .. name_bytes / 2];

            const next_off = info.NextEntryOffset;
            if (next_off == 0) {
                it.done = true;
            } else {
                if (next_off < name_off) return error.Corrupt;
                it.off = off + next_off;
            }
            if (isDotOrDotDot(name)) continue;
            const attrs = info.FileAttributes;
            return .{
                .name = name,
                .attrs = attrs,
                .size = @bitCast(info.EndOfFile),
                .mtime = info.LastWriteTime,
                .ctime = info.CreationTime,
                .atime = info.LastAccessTime,
                .reparse_tag = if (attrs.REPARSE_POINT) info.EaSize else 0,
            };
        }
        return null;
    }
};

/// 把 `buf`（一次 NtQueryDirectoryFile 返回的有效字节）里的所有条目追加到 `list`，跳过 `.` 和 `..`。
pub fn appendAll(list: *entries.List, gpa: std.mem.Allocator, buf: []const u8) ParseError!void {
    var it: Iterator = .init(buf);
    while (try it.next()) |e| {
        try list.append(gpa, e.name, .{ .attrs = e.attrs, .size = e.size, .mtime = e.mtime, .ctime = e.ctime, .atime = e.atime, .reparse_tag = e.reparse_tag });
    }
}

pub const DirectoryFilter = struct {
    visibility: entries.Visibility = .{},
    hide_system: bool = false,
};

pub fn appendDirectories(list: *entries.List, gpa: std.mem.Allocator, buf: []const u8, filter: DirectoryFilter) ParseError!void {
    var it: Iterator = .init(buf);
    while (try it.next()) |e| {
        if (!e.attrs.DIRECTORY or (e.attrs.SYSTEM and filter.hide_system) or !filter.visibility.shows(e.attrs)) continue;
        try list.append(gpa, e.name, .{ .attrs = e.attrs, .size = 0, .mtime = 0 });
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

test "directory batch filtering skips files and excluded directories before append" {
    var storage: [1024]u8 align(8) = undefined;
    const buf = buildBuffer(&storage, &.{
        .{ .name = L("."), .attrs = .{ .DIRECTORY = true }, .size = 0 },
        .{ .name = L("file.txt"), .attrs = .{}, .size = 19 },
        .{ .name = L("hidden"), .attrs = .{ .DIRECTORY = true, .HIDDEN = true }, .size = 0 },
        .{ .name = L("system"), .attrs = .{ .DIRECTORY = true, .SYSTEM = true }, .size = 0 },
        .{ .name = L("visible"), .attrs = .{ .DIRECTORY = true, .READONLY = true }, .size = 0 },
    });
    var list: entries.List = .{};
    defer list.deinit(t.allocator);
    try appendDirectories(&list, t.allocator, buf, .{ .visibility = .{ .hide_hidden = true }, .hide_system = true });
    try t.expectEqual(@as(usize, 1), list.len());
    try t.expectEqualSlices(u16, L("visible"), list.name(0));
    try t.expect(list.items.items(.attrs)[0].READONLY);
}
