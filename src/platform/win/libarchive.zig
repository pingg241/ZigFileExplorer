//! Windows 自带的 libarchive（System32\archiveint.dll，Windows 11 23H2 起资源管理器就是用它打开 RAR 的）。
//! 用到时才加载（lazydll）：没有这个 DLL 的系统上 `available()` 返回 false，RAR 报“这个系统不支持”。
//! 函数签名照 libarchive 的 archive.h / archive_entry.h：返回码 ARCHIVE_OK 0、EOF 1、WARN -20、
//! FAILED -25、FATAL -30；Windows 上 la_int64_t 是 __int64，time_t 是 64 位，mode_t 是 unsigned short。

const std = @import("std");
const lazydll = @import("lazydll.zig");

pub const OK = 0;
pub const EOF = 1;
pub const WARN = -20;
pub const FAILED = -25;
pub const FATAL = -30;
/// archive_entry.h：AE_IFMT 0170000、AE_IFDIR 0040000
pub const AE_IFMT = 0o170000;
pub const AE_IFDIR = 0o040000;

pub const Archive = opaque {};
pub const Entry = opaque {};

const dll = "archiveint.dll";
fn P(comptime sym: [:0]const u8, comptime F: type) type {
    return lazydll.Proc(dll, sym, F);
}

const read_new = P("archive_read_new", *const fn () callconv(.c) ?*Archive);
const support_rar = P("archive_read_support_format_rar", *const fn (*Archive) callconv(.c) c_int);
const support_rar5 = P("archive_read_support_format_rar5", *const fn (*Archive) callconv(.c) c_int);
const open_memory = P("archive_read_open_memory", *const fn (*Archive, *const anyopaque, usize) callconv(.c) c_int);
const next_header = P("archive_read_next_header", *const fn (*Archive, *?*Entry) callconv(.c) c_int);
const read_data = P("archive_read_data", *const fn (*Archive, *anyopaque, usize) callconv(.c) isize);
const read_free = P("archive_read_free", *const fn (*Archive) callconv(.c) c_int);
const error_string = P("archive_error_string", *const fn (*Archive) callconv(.c) ?[*:0]const u8);
const pathname_w = P("archive_entry_pathname_w", *const fn (*Entry) callconv(.c) ?[*:0]const u16);
const pathname_utf8 = P("archive_entry_pathname_utf8", *const fn (*Entry) callconv(.c) ?[*:0]const u8);
const entry_size = P("archive_entry_size", *const fn (*Entry) callconv(.c) i64);
const entry_mtime = P("archive_entry_mtime", *const fn (*Entry) callconv(.c) i64);
const entry_mtime_is_set = P("archive_entry_mtime_is_set", *const fn (*Entry) callconv(.c) c_int);
const entry_filetype = P("archive_entry_filetype", *const fn (*Entry) callconv(.c) u32);
const entry_is_encrypted = P("archive_entry_is_encrypted", *const fn (*Entry) callconv(.c) c_int);

/// 列目录和解压都要用到的函数是不是都有。
pub fn available() bool {
    return read_new.get() != null and support_rar.get() != null and open_memory.get() != null and
        next_header.get() != null and read_data.get() != null and read_free.get() != null and
        entry_size.get() != null and entry_filetype.get() != null and
        (pathname_w.get() != null or pathname_utf8.get() != null);
}

/// 只认 RAR（RAR4 和 RAR5）、从内存里读的读取器。调用前先 `available()`。
pub const Reader = struct {
    a: *Archive,

    pub fn open(bytes: []const u8) !Reader {
        const a = read_new.get().?() orelse return error.OutOfMemory;
        errdefer _ = read_free.get().?(a);
        if (support_rar.get().?(a) != OK) return error.UnsupportedArchive;
        if (support_rar5.get()) |f| _ = f(a); // 老版本 libarchive 没有 RAR5，就只认 RAR4
        if (open_memory.get().?(a, bytes.ptr, bytes.len) != OK) return error.BadArchive;
        return .{ .a = a };
    }

    pub fn close(self: Reader) void {
        _ = read_free.get().?(self.a);
    }

    /// 下一项；读完返回 null。没读的数据下次 next 时自动跳过。
    pub fn next(self: Reader) !?*Entry {
        var e: ?*Entry = null;
        const r = next_header.get().?(self.a, &e);
        if (r == EOF) return null;
        if (r < WARN) return error.BadArchive;
        return e orelse error.BadArchive;
    }

    /// 读当前项的数据，返回读到的字节数，0 = 读完。
    pub fn read(self: Reader, buf: []u8) !usize {
        const n = read_data.get().?(self.a, buf.ptr, buf.len);
        if (n < 0) return error.BadArchive;
        return @intCast(n);
    }

    pub fn errorText(self: Reader) ?[]const u8 {
        const f = error_string.get() orelse return null;
        const s = f(self.a) orelse return null;
        return std.mem.span(s);
    }
};

/// 项的名字：UTF-16（`pathname_w`），没有就是 UTF-8（返回在 `.utf8`）。
pub const Name = union(enum) { utf16: []const u16, utf8: []const u8 };

pub fn name(e: *Entry) ?Name {
    if (pathname_w.get()) |f| if (f(e)) |p| return .{ .utf16 = std.mem.span(p) };
    if (pathname_utf8.get()) |f| if (f(e)) |p| return .{ .utf8 = std.mem.span(p) };
    return null;
}

pub fn size(e: *Entry) u64 {
    const s = entry_size.get().?(e);
    return if (s < 0) 0 else @intCast(s);
}

pub fn isDir(e: *Entry) bool {
    return entry_filetype.get().?(e) & AE_IFMT == AE_IFDIR;
}

/// 修改时间（Unix 秒）；没有记就是 null。
pub fn mtime(e: *Entry) ?i64 {
    const f = entry_mtime.get() orelse return null;
    if (entry_mtime_is_set.get()) |set| if (set(e) == 0) return null;
    return f(e);
}

pub fn encrypted(e: *Entry) bool {
    const f = entry_is_encrypted.get() orelse return false;
    return f(e) != 0;
}

/// RAR 的标记：RAR4 `Rar!\x1a\x07\x00`，RAR5 `Rar!\x1a\x07\x01\x00`。
pub fn isRar(bytes: []const u8) bool {
    return std.mem.startsWith(u8, bytes, "Rar!\x1a\x07\x00") or std.mem.startsWith(u8, bytes, "Rar!\x1a\x07\x01\x00");
}

test isRar {
    try std.testing.expect(isRar("Rar!\x1a\x07\x01\x00\x33"));
    try std.testing.expect(isRar("Rar!\x1a\x07\x00\xcf"));
    try std.testing.expect(!isRar("PK\x03\x04"));
    try std.testing.expect(!isRar("Rar!"));
}
