//! “类型”列的文字（“文本文档”“JPEG 图像”“文件夹”“XYZ 文件”……），和资源管理器显示的完全一样。
//!
//! 资源管理器对每个文件取一次类型名（IShellFolder2::GetDetailsEx → 关联查询）。类型名其实只取决于
//! 扩展名，所以这里每种扩展名只问一次 SHGetFileInfoW（SHGFI_TYPENAME | SHGFI_USEFILEATTRIBUTES：
//! 不碰磁盘，只按扩展名查关联，取到的就是系统本地化过的名字，连“XYZ 文件”这种未知类型的写法也一样），
//! 之后从哈希表里拿。一个 10 万项的文件夹通常只有几十种扩展名，也就只调几十次。
//! 文档：https://learn.microsoft.com/windows/win32/api/shellapi/nf-shellapi-shgetfileinfow

const std = @import("std");
const core = @import("core");
const win32 = @import("../platform/win/win32.zig");

const L = std.unicode.utf8ToUtf16LeStringLiteral;

const SHGFI_TYPENAME: u32 = 0x400; // shellapi.h
const FILE_ATTRIBUTE_NORMAL: u32 = 0x80;
const FILE_ATTRIBUTE_DIRECTORY: u32 = 0x10;

const max_ext = 40;

pub const Cache = struct {
    map: std.HashMapUnmanaged([]const u16, []const u16, Ctx, 80) = .empty,
    arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator),
    folder: ?[]const u16 = null,

    pub fn deinit(c: *Cache) void {
        c.map.deinit(c.arena.child_allocator);
        c.arena.deinit();
    }

    /// 文件夹 / 文件的类型名。返回的切片在 Cache 活着期间一直有效。
    pub fn get(c: *Cache, name: []const u16, is_dir: bool) []const u16 {
        if (is_dir) {
            if (c.folder == null) c.folder = c.ask(L("folder"), FILE_ATTRIBUTE_DIRECTORY) orelse L("文件夹");
            return c.folder.?;
        }
        const ext = core.entries.extension(name);
        if (ext.len > max_ext) return L("文件");
        var low: [max_ext]u16 = undefined;
        for (ext, low[0..ext.len]) |ch, *o| o.* = if (ch >= 'A' and ch <= 'Z') ch + 32 else ch;
        const key = low[0..ext.len];
        if (c.map.get(key)) |v| return v;

        // 没有扩展名时问 “file” 本身（系统给出“文件”）
        var q: [max_ext + 6:0]u16 = undefined;
        var n: usize = 0;
        if (ext.len == 0) {
            for (L("file")) |ch| {
                q[n] = ch;
                n += 1;
            }
        } else {
            q[0] = '.';
            @memcpy(q[1..][0..ext.len], ext);
            n = 1 + ext.len;
        }
        q[n] = 0;
        const v = c.ask(q[0..n :0], FILE_ATTRIBUTE_NORMAL) orelse L("文件");
        const k = c.arena.allocator().dupe(u16, key) catch return v;
        c.map.put(c.arena.child_allocator, k, v) catch {};
        return v;
    }

    fn ask(c: *Cache, path: [:0]const u16, attrs: u32) ?[]const u16 {
        var sfi: win32.SHFILEINFOW = .{};
        if (win32.SHGetFileInfoW(path.ptr, attrs, &sfi, @sizeOf(win32.SHFILEINFOW), SHGFI_TYPENAME | win32.SHGFI_USEFILEATTRIBUTES) == 0) return null;
        const s = std.mem.sliceTo(&sfi.szTypeName, 0);
        if (s.len == 0) return null;
        return c.arena.allocator().dupe(u16, s) catch null;
    }
};

/// “此电脑”里驱动器的类型。
pub fn driveType(root: [:0]const u16) []const u16 {
    return switch (win32.GetDriveTypeW(root.ptr)) {
        2 => L("可移动磁盘"),
        3 => L("本地磁盘"),
        4 => L("网络驱动器"),
        5 => L("CD 驱动器"),
        6 => L("RAM 磁盘"),
        else => L("驱动器"),
    };
}

const Ctx = struct {
    pub fn hash(_: Ctx, k: []const u16) u64 {
        return std.hash.Wyhash.hash(0, std.mem.sliceAsBytes(k));
    }
    pub fn eql(_: Ctx, a: []const u16, b: []const u16) bool {
        return std.mem.eql(u16, a, b);
    }
};
