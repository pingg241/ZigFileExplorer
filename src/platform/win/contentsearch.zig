//! `content:` 筛选的读文件部分：打开文件（相对父目录句柄，不拼路径），分块读，块与块之间重叠，
//! 在字节里找（core/contentmatch.zig）。找到就停，不读完整个文件。
//!
//! 图片、音视频、压缩包、可执行文件不读（资源管理器的内容搜索靠 IFilter，这几类也没有文字可搜），
//! 超过 256 MiB 的文件也不读。

const std = @import("std");
const windows = std.os.windows;
const core = @import("core");
const win32 = @import("win32.zig");
const nt = @import("nt.zig");

pub const buf_size = 256 * 1024;
const max_file: u64 = 256 << 20;

extern "kernel32" fn WideCharToMultiByte(u32, u32, [*]const u16, i32, ?[*]u8, i32, ?[*:0]const u8, ?*i32) callconv(.winapi) i32;
extern "kernel32" fn GetACP() callconv(.winapi) u32;

/// 按要搜的文字编好几种编码的字节（UTF-8、UTF-16LE、系统 ANSI 代码页）。
pub fn needles(text: []const u16) core.contentmatch.Needles {
    var ansi: [core.contentmatch.max_bytes]u8 = undefined;
    var n: i32 = 0;
    if (GetACP() != 65001 and text.len > 0 and text.len <= ansi.len / 2) {
        n = WideCharToMultiByte(0, 0, text.ptr, @intCast(text.len), &ansi, ansi.len, null, null); // CP_ACP
    }
    return .init(text, ansi[0..@intCast(@max(0, n))]);
}

/// 这类文件不读内容。
pub fn skip(name: []align(1) const u16, size: u64) bool {
    if (size == 0 or size > max_file) return true;
    var buf: [64]u16 = undefined;
    const n = @min(name.len, buf.len);
    for (buf[0..n], name[name.len - n ..]) |*d, s| d.* = s;
    return switch (core.filetype.classify(buf[0..n])) {
        .image, .video, .audio, .archive, .executable => true,
        else => false,
    };
}

/// 文件（`root` 下的相对名字，`root` 为 null 时 `name` 是 NT 绝对路径）里有没有 `nd`。
pub fn fileContains(root: ?windows.HANDLE, name: []align(1) const u16, nd: *const core.contentmatch.Needles, buf: []u8) bool {
    if (nd.n == 0) return true;
    var name_buf: [core.path.max_len]u16 = undefined;
    if (name.len > name_buf.len) return false;
    for (name_buf[0..name.len], name) |*d, s| d.* = s;
    const h = switch (nt.open(root, name_buf[0..name.len], .{ .SPECIFIC = .{ .FILE = .{ .READ_DATA = true } } }, .OPEN, .{ .non_dir = true, .backup = true }, .{})) {
        .ok => |h| h,
        .err => return false,
    };
    defer nt.close(h);
    const keep = nd.longest() - 1;
    var have: usize = 0; // buf 开头是上一块末尾留下的 keep 个字节
    while (true) {
        var got: u32 = 0;
        if (!win32.ReadFile(h, buf[have..].ptr, @intCast(buf.len - have), &got, null).toBool() or got == 0) return false;
        const end = have + got;
        if (nd.findIn(buf[0..end])) return true;
        const k = @min(keep, end);
        std.mem.copyForwards(u8, buf[0..k], buf[end - k .. end]);
        have = k;
    }
}
