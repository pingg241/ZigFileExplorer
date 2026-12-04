//! “类型”列的文字（“文本文档”“JPEG 图像”“文件夹”“XYZ 文件”……），和资源管理器显示的完全一样。
//!
//! 资源管理器对每个文件取一次类型名（IShellFolder2::GetDetailsEx → 关联查询）。类型名其实只取决于
//! 扩展名，所以这里每种扩展名只问一次 SHGetFileInfoW（SHGFI_TYPENAME | SHGFI_USEFILEATTRIBUTES：
//! 不碰磁盘，只按扩展名查关联，取到的就是系统本地化过的名字，连“XYZ 文件”这种未知类型的写法也一样），
//! 之后从哈希表里拿。一个 10 万项的文件夹通常只有几十种扩展名，也就只调几十次。
//! 文档：https://learn.microsoft.com/windows/win32/api/shellapi/nf-shellapi-shgetfileinfow
//!
//! 例外是没有登记过的扩展名（`HKEY_CLASSES_ROOT\.xyz` 不存在）：系统给的是固定写法“XYZ 文件”。
//! 像 `app.log.1`、`备份.2024-01-01` 这种文件夹，几乎每个文件的“扩展名”都不一样，每个都去问一遍
//! SHGetFileInfoW 很慢（滚动时每行几十微秒），也会把表撑大。所以先看注册表里有没有这个扩展名，
//! 没有就照系统的写法自己拼（写法本身在启动后第一次用到时，拿一个不存在的扩展名问系统一次得到，跟着系统语言走）。

const std = @import("std");
const core = @import("core");
const i18n = core.i18n;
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
    /// 未登记扩展名的写法：前缀 + 扩展名（大写或原样）+ 后缀；null = 还没问过，`ok == false` = 问不出来，退回每种问一次
    generic: ?Generic = null,
    /// 拼出来的名字放在这里轮流用（调用方拿到就立刻画 / 量，不会留到 64 次以后）
    ring: [64][max_ext + 32]u16 = undefined,
    ring_next: usize = 0,

    pub fn deinit(c: *Cache) void {
        c.map.deinit(c.arena.child_allocator);
        c.arena.deinit();
    }

    /// 文件夹 / 文件的类型名。登记过的类型返回的切片在 Cache 活着期间一直有效；
    /// 未登记扩展名拼出来的名字只保证到再取 64 次之前有效（拿到就画、就量）。
    pub fn get(c: *Cache, name: []const u16, is_dir: bool) []const u16 {
        if (is_dir) {
            if (c.folder == null) c.folder = c.ask(L("folder"), FILE_ATTRIBUTE_DIRECTORY) orelse i18n.T("文件夹");
            return c.folder.?;
        }
        const ext = core.entries.extension(name);
        if (ext.len > max_ext) return i18n.T("文件");
        var low: [max_ext]u16 = undefined;
        for (ext, low[0..ext.len]) |ch, *o| o.* = if (ch >= 'A' and ch <= 'Z') ch + 32 else ch;
        const key = low[0..ext.len];
        if (c.map.get(key)) |v| return v;
        if (ext.len > 0) if (c.unregistered(ext)) |v| return v;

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
        const v = c.ask(q[0..n :0], FILE_ATTRIBUTE_NORMAL) orelse i18n.T("文件");
        const k = c.arena.allocator().dupe(u16, key) catch return v;
        c.map.put(c.arena.child_allocator, k, v) catch {};
        return v;
    }

    /// 扩展名没有在 HKEY_CLASSES_ROOT 下登记时，按系统的写法拼出类型名；登记了（或拼不了）返回 null。
    fn unregistered(c: *Cache, ext: []const u16) ?[]const u16 {
        for (ext) |ch| if (ch < 0x20 or ch >= 0x7F) return null; // 只处理 ASCII，大小写转换和系统一致
        const g = c.genericForm() orelse return null;
        var q: [max_ext + 2:0]u16 = undefined;
        q[0] = '.';
        @memcpy(q[1..][0..ext.len], ext);
        q[1 + ext.len] = 0;
        var key: ?win32.HKEY = null;
        if (win32.RegOpenKeyExW(win32.HKEY_CLASSES_ROOT, &q, 0, win32.KEY_QUERY_VALUE, &key) == 0) {
            _ = win32.RegCloseKey(key.?);
            return null;
        }
        const buf = &c.ring[c.ring_next];
        c.ring_next = (c.ring_next + 1) % c.ring.len;
        const n = g.prefix.len + ext.len + g.suffix.len;
        if (n > buf.len) return null;
        @memcpy(buf[0..g.prefix.len], g.prefix);
        for (ext, buf[g.prefix.len..][0..ext.len]) |ch, *o| o.* = if (g.upper and ch >= 'a' and ch <= 'z') ch - 32 else ch;
        @memcpy(buf[g.prefix.len + ext.len ..][0..g.suffix.len], g.suffix);
        return buf[0..n];
    }

    fn genericForm(c: *Cache) ?Generic {
        if (c.generic == null) c.generic = probeGeneric(c);
        return if (c.generic.?.ok) c.generic.? else null;
    }

    fn probeGeneric(c: *Cache) Generic {
        const fail: Generic = .{ .ok = false };
        const probe = L("zfeprobeq7x");
        var q: [probe.len + 2:0]u16 = undefined;
        q[0] = '.';
        @memcpy(q[1..][0..probe.len], probe);
        q[probe.len + 1] = 0;
        var key: ?win32.HKEY = null;
        if (win32.RegOpenKeyExW(win32.HKEY_CLASSES_ROOT, &q, 0, win32.KEY_QUERY_VALUE, &key) == 0) {
            _ = win32.RegCloseKey(key.?);
            return fail;
        }
        const name = c.ask(&q, FILE_ATTRIBUTE_NORMAL) orelse return fail;
        var upper: [probe.len]u16 = undefined;
        for (probe, &upper) |ch, *o| o.* = if (ch >= 'a' and ch <= 'z') ch - 32 else ch;
        if (std.mem.indexOf(u16, name, &upper)) |i| return .{ .ok = true, .upper = true, .prefix = name[0..i], .suffix = name[i + probe.len ..] };
        if (std.mem.indexOf(u16, name, probe)) |i| return .{ .ok = true, .upper = false, .prefix = name[0..i], .suffix = name[i + probe.len ..] };
        return fail;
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
        2 => i18n.T("可移动磁盘"),
        3 => i18n.T("本地磁盘"),
        4 => i18n.T("网络驱动器"),
        5 => i18n.T("CD 驱动器"),
        6 => i18n.T("RAM 磁盘"),
        else => i18n.T("驱动器"),
    };
}

const Generic = struct {
    ok: bool,
    upper: bool = true,
    prefix: []const u16 = &.{},
    suffix: []const u16 = &.{},
};

const Ctx = struct {
    pub fn hash(_: Ctx, k: []const u16) u64 {
        return std.hash.Wyhash.hash(0, std.mem.sliceAsBytes(k));
    }
    pub fn eql(_: Ctx, a: []const u16, b: []const u16) bool {
        return std.mem.eql(u16, a, b);
    }
};
