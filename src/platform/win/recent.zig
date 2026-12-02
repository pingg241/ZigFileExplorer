//! 最近使用的文件：系统的“最近使用的项目”文件夹（FOLDERID_Recent，%AppData%\Microsoft\Windows\Recent）
//! 里每打开一个文件就留一个指向它的 .lnk。我们列出这些 .lnk，自己解析出目标（core/lnk.zig，按 MS-SHLLINK），
//! 目标的属性、大小也直接用 .lnk 头里记的，不再逐个访问目标文件（目标在网络盘上时也不卡）；
//! “最近使用”的时间用 .lnk 自己的修改时间。同一个目标只留最新的一条。
//! 解析不了的（只有 IDList 的快捷方式）退回 IShellLink::GetPath。两种做法的对比见基准第 26 节。

const std = @import("std");
const core = @import("core");
const win32 = @import("win32.zig");
const com = @import("com.zig");

const L = std.unicode.utf8ToUtf16LeStringLiteral;
const Allocator = std.mem.Allocator;

pub const FOLDERID_Recent: std.os.windows.GUID = .{ .Data1 = 0xae50c081, .Data2 = 0xebd2, .Data3 = 0x438a, .Data4 = .{ 0x86, 0x55, 0x8a, 0x09, 0x2e, 0x34, 0x98, 0x7a } }; // knownfolders.h

pub const Item = struct {
    /// 指向的文件或文件夹
    target: []u16,
    /// 快捷方式本身（“从最近使用中删除”删的是它）
    lnk: []u16,
    attrs: u32,
    size: u64,
    /// 最近一次使用的时间（.lnk 的修改时间，FILETIME 刻度）
    used: i64,
};

pub const Items = struct {
    arena: std.heap.ArenaAllocator,
    items: []Item = &.{},
    /// 自己解析不了、退回 IShellLink 的个数
    shell_fallbacks: usize = 0,

    pub fn deinit(self: *Items) void {
        self.arena.deinit();
    }
};

const FILE_SHARE_READ = 0x1; // winnt.h
const FILE_SHARE_WRITE = 0x2;
const FILE_SHARE_DELETE = 0x4;

pub fn recentFolder(buf: *[core.path.max_len]u16) ?[]const u16 {
    var raw: ?[*:0]u16 = null;
    if (win32.SHGetKnownFolderPath(&FOLDERID_Recent, 0, null, &raw) < 0) return null;
    defer win32.CoTaskMemFree(raw);
    const p = std.mem.span(raw orelse return null);
    if (p.len >= buf.len) return null;
    @memcpy(buf[0..p.len], p);
    return buf[0..p.len];
}

pub fn ansi(s: []const u8, out: []u16) ?[]const u16 {
    if (s.len == 0) return out[0..0];
    const n = win32.MultiByteToWideChar(win32.CP_ACP, 0, s.ptr, @intCast(s.len), out.ptr, @intCast(out.len));
    if (n <= 0) return null;
    return out[0..@intCast(n)];
}

/// 读一个 .lnk 的全部字节（快捷方式都很小，超过 64 KB 的不要）。
pub fn readSmall(path: [*:0]const u16, buf: []u8) ?[]const u8 {
    const h = win32.CreateFileW(path, win32.GENERIC_READ, FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE, null, win32.OPEN_EXISTING, 0, null);
    if (h == std.os.windows.INVALID_HANDLE_VALUE) return null;
    defer std.os.windows.CloseHandle(h);
    var got: u32 = 0;
    if (!win32.ReadFile(h, buf.ptr, @intCast(buf.len), &got, null).toBool()) return null;
    return buf[0..got];
}

/// 列出最近使用的文件，按使用时间从新到旧。`shell_fallback`：自己解析不了时用不用 IShellLink（要 COM）。
pub fn list(gpa: Allocator, shell_fallback: bool) !Items {
    var out: Items = .{ .arena = .init(gpa) };
    errdefer out.deinit();
    const a = out.arena.allocator();
    var dir_buf: [core.path.max_len]u16 = undefined;
    const dir = recentFolder(&dir_buf) orelse return out;

    var pat: [core.path.max_len + 8]u16 = undefined;
    @memcpy(pat[0..dir.len], dir);
    const tail = L("\\*.lnk");
    @memcpy(pat[dir.len..][0..tail.len], tail);
    pat[dir.len + tail.len] = 0;
    var fd: win32.WIN32_FIND_DATAW = undefined;
    const h = win32.FindFirstFileExW(pat[0 .. dir.len + tail.len :0], win32.FindExInfoBasic, &fd, win32.FindExSearchNameMatch, null, win32.FIND_FIRST_EX_LARGE_FETCH);
    if (h == std.os.windows.INVALID_HANDLE_VALUE) return out;
    defer _ = win32.FindClose(h);

    var items: std.ArrayList(Item) = .empty;
    const data = try gpa.alloc(u8, 64 * 1024);
    defer gpa.free(data);
    var full: [core.path.max_len + 1]u16 = undefined;
    var target: [core.path.max_len]u16 = undefined;
    var more = true;
    while (more) : (more = win32.FindNextFileW(h, &fd).toBool()) {
        const name = std.mem.sliceTo(&fd.cFileName, 0);
        if (fd.dwFileAttributes & win32.FILE_ATTRIBUTE_DIRECTORY != 0) continue;
        const fp = core.path.join(full[0..core.path.max_len], dir, name) catch continue;
        full[fp.len] = 0;
        const used = @as(i64, fd.ftLastWriteTime.dwHighDateTime) << 32 | fd.ftLastWriteTime.dwLowDateTime;
        const bytes = readSmall(full[0..fp.len :0], data) orelse continue;
        var it: Item = undefined;
        if (core.lnk.parse(bytes, &target, ansi)) |t| {
            it = .{ .target = try a.dupe(u16, t.path), .lnk = undefined, .attrs = t.attrs, .size = t.size, .used = used };
        } else if (shell_fallback) {
            const p = resolveShell(full[0..fp.len :0], &target) orelse continue;
            out.shell_fallbacks += 1;
            it = .{ .target = try a.dupe(u16, p), .lnk = undefined, .attrs = 0, .size = 0, .used = used };
        } else continue;
        if (core.path.kind(it.target) == null) continue;
        it.lnk = try a.dupe(u16, fp);
        try items.append(a, it);
    }

    std.mem.sort(Item, items.items, {}, struct {
        fn lt(_: void, x: Item, y: Item) bool {
            return x.used > y.used;
        }
    }.lt);
    // 同一个目标只留最新的一条（排过序，第一次见到的就是最新的）
    var seen: std.HashMapUnmanaged([]const u16, void, NameCtx, 80) = .empty;
    defer seen.deinit(gpa);
    var w: usize = 0;
    for (items.items) |it| {
        const gop = try seen.getOrPut(gpa, it.target);
        if (gop.found_existing) continue;
        items.items[w] = it;
        w += 1;
    }
    out.items = items.items[0..w];
    return out;
}

const NameCtx = struct {
    pub fn hash(_: NameCtx, k: []const u16) u64 {
        var h = std.hash.Wyhash.init(0);
        for (k) |c| {
            const l: u16 = if (c >= 'A' and c <= 'Z') c + 32 else c;
            h.update(std.mem.asBytes(&l));
        }
        return h.final();
    }
    pub fn eql(_: NameCtx, x: []const u16, y: []const u16) bool {
        if (x.len != y.len) return false;
        for (x, y) |p, q| {
            const lp: u16 = if (p >= 'A' and p <= 'Z') p + 32 else p;
            const lq: u16 = if (q >= 'A' and q <= 'Z') q + 32 else q;
            if (lp != lq) return false;
        }
        return true;
    }
};

// ---------------------------------------------------------------- IShellLink（退路和基准对照）

const CLSID_ShellLink = com.GUID.parse("{00021401-0000-0000-c000-000000000046}"); // shobjidl.h
const IID_IShellLinkW = com.GUID.parse("{000214f9-0000-0000-c000-000000000046}");
const IID_IPersistFile = com.GUID.parse("{0000010b-0000-0000-c000-000000000046}"); // objidl.h

const Obj = opaque {};

/// IShellLinkW::GetPath（槽位 3），先 IPersistFile::Load（槽位 5）。调用线程要已经初始化过 COM。
pub fn resolveShell(lnk: [*:0]const u16, out: []u16) ?[]const u16 {
    var raw: ?*anyopaque = null;
    if (win32.CoCreateInstance(&CLSID_ShellLink, null, win32.CLSCTX_INPROC_SERVER, &IID_IShellLinkW, &raw) < 0) return null;
    const link: *Obj = @ptrCast(raw.?);
    defer com.release(link);
    var pf_raw: ?*anyopaque = null;
    if (!com.queryInterface(link, &IID_IPersistFile, &pf_raw)) return null;
    const pf: *Obj = @ptrCast(pf_raw.?);
    defer com.release(pf);
    const STGM_READ = 0; // objbase.h
    if (com.call(fn (*Obj, [*:0]const u16, u32) callconv(.winapi) i32, pf, 5, .{ lnk, STGM_READ }) < 0) return null;
    // fFlags = 0：标准的长路径（环境变量已展开）
    if (com.call(fn (*Obj, [*]u16, i32, ?*win32.WIN32_FIND_DATAW, u32) callconv(.winapi) i32, link, 3, .{ out.ptr, @as(i32, @intCast(out.len)), null, 0 }) != 0) return null;
    const n = std.mem.indexOfScalar(u16, out, 0) orelse return null;
    if (n == 0) return null;
    return out[0..n];
}

/// 用 Shell 建一个快捷方式（IShellLinkW::SetPath 槽位 20 + IPersistFile::Save 槽位 6）。基准用。
pub fn createShell(lnk: [*:0]const u16, target: [*:0]const u16) bool {
    var raw: ?*anyopaque = null;
    if (win32.CoCreateInstance(&CLSID_ShellLink, null, win32.CLSCTX_INPROC_SERVER, &IID_IShellLinkW, &raw) < 0) return false;
    const link: *Obj = @ptrCast(raw.?);
    defer com.release(link);
    if (com.call(fn (*Obj, [*:0]const u16) callconv(.winapi) i32, link, 20, .{target}) < 0) return false;
    var pf_raw: ?*anyopaque = null;
    if (!com.queryInterface(link, &IID_IPersistFile, &pf_raw)) return false;
    const pf: *Obj = @ptrCast(pf_raw.?);
    defer com.release(pf);
    return com.call(fn (*Obj, [*:0]const u16, win32.BOOL) callconv(.winapi) i32, pf, 6, .{ lnk, win32.BOOL.TRUE }) >= 0;
}
