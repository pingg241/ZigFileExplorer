//! 库（文档、图片、音乐、视频……）：%AppData%\Microsoft\Windows\Libraries（FOLDERID_Libraries）下
//! 每个库是一个 .library-ms 文件。我们自己读这些文件（core/library.zig），名字里的资源串用 SHLoadIndirectString 取，
//! “knownfolder:{GUID}”用 SHGetKnownFolderPath 换成真实路径。
//! 某个位置自己解析不了（url 既不是 knownfolder: 也不是绝对路径）时，整个库退回 Shell 的 IShellLibrary::GetFolders。
//! 两种做法的速度和结果对比见基准第 27 节。

const std = @import("std");
const core = @import("core");
const win32 = @import("win32.zig");
const com = @import("com.zig");
const shell = @import("shell.zig");
const recent = @import("recent.zig");

const L = std.unicode.utf8ToUtf16LeStringLiteral;
const Allocator = std.mem.Allocator;

pub const FOLDERID_Libraries: std.os.windows.GUID = .{ .Data1 = 0x1b3ea5dc, .Data2 = 0xb587, .Data3 = 0x4786, .Data4 = .{ 0xb4, 0xef, 0xbd, 0x1d, 0xc3, 0x32, 0xae, 0xae } }; // knownfolders.h

pub const Lib = struct {
    /// 显示的名字（“文档”）
    label: []u16,
    /// .library-ms 文件的完整路径（取图标、交给 Shell 用）
    file: []u16,
    /// 包含的文件夹（真实路径），默认保存位置排第一
    folders: [][]u16,
    pinned: bool,
    /// 名字写在文件的 <name> 里（系统自带的库是资源串）；没有的话名字就是文件名，改文件名就是给库改名
    named: bool = false,
    /// 自己解析不了，用的是 IShellLibrary
    shell_fallback: bool = false,
};

pub const Libs = struct {
    arena: std.heap.ArenaAllocator,
    items: []Lib = &.{},
    /// 库文件夹本身（导航窗格拿它的图标）
    dir: []u16 = &.{},

    pub fn deinit(self: *Libs) void {
        self.arena.deinit();
    }

    pub fn find(self: *const Libs, label: []const u16) ?*const Lib {
        for (self.items) |*l| if (eqlNoCase(l.label, label)) return l;
        return null;
    }
};

extern "shlwapi" fn SHLoadIndirectString([*:0]const u16, [*]u16, u32, ?*anyopaque) callconv(.winapi) i32;

pub fn libraryFolder(buf: *[core.path.max_len]u16) ?[]const u16 {
    return knownFolder(&FOLDERID_Libraries, buf);
}

pub const FOLDERID_Pictures: std.os.windows.GUID = .{ .Data1 = 0x33e28130, .Data2 = 0x4e1e, .Data3 = 0x4676, .Data4 = .{ 0x83, 0x5a, 0x98, 0x39, 0x5c, 0x3b, 0xc3, 0xbb } }; // knownfolders.h

/// “图片”文件夹（FOLDERID_Pictures）的真实路径。
pub fn picturesFolder(buf: *[core.path.max_len]u16) ?[]const u16 {
    return knownFolder(&FOLDERID_Pictures, buf);
}

/// “图片”库（Pictures.library-ms，文件名不随语言变）。
pub fn picturesLibrary(libs: *const Libs) ?*const Lib {
    for (libs.items) |*l| {
        const base = l.file[(std.mem.lastIndexOfScalar(u16, l.file, '\\') orelse 0) + 1 ..];
        if (eqlNoCase(base, L("Pictures.library-ms"))) return l;
    }
    return null;
}

pub fn knownFolder(id: *const std.os.windows.GUID, buf: *[core.path.max_len]u16) ?[]const u16 {
    var raw: ?[*:0]u16 = null;
    if (win32.SHGetKnownFolderPath(id, 0, null, &raw) < 0) return null;
    defer win32.CoTaskMemFree(raw);
    const p = std.mem.span(raw orelse return null);
    if (p.len >= buf.len) return null;
    @memcpy(buf[0..p.len], p);
    return buf[0..p.len];
}

/// 列出所有库，按名字排序。`shell_fallback`：自己解析不了的库要不要交给 IShellLibrary（要 COM）。
pub fn list(gpa: Allocator, shell_fallback: bool) !Libs {
    var out: Libs = .{ .arena = .init(gpa) };
    errdefer out.deinit();
    const a = out.arena.allocator();
    var dir_buf: [core.path.max_len]u16 = undefined;
    const dir = libraryFolder(&dir_buf) orelse return out;
    out.dir = try a.dupe(u16, dir);

    var pat: [core.path.max_len + 16]u16 = undefined;
    @memcpy(pat[0..dir.len], dir);
    const tail = L("\\*.library-ms");
    @memcpy(pat[dir.len..][0..tail.len], tail);
    pat[dir.len + tail.len] = 0;
    var fd: win32.WIN32_FIND_DATAW = undefined;
    const h = win32.FindFirstFileExW(pat[0 .. dir.len + tail.len :0], win32.FindExInfoBasic, &fd, win32.FindExSearchNameMatch, null, 0);
    if (h == std.os.windows.INVALID_HANDLE_VALUE) return out;
    defer _ = win32.FindClose(h);

    var items: std.ArrayList(Lib) = .empty;
    const data = try gpa.alloc(u8, 256 * 1024);
    defer gpa.free(data);
    var full: [core.path.max_len + 1]u16 = undefined;
    var more = true;
    while (more) : (more = win32.FindNextFileW(h, &fd).toBool()) {
        if (fd.dwFileAttributes & win32.FILE_ATTRIBUTE_DIRECTORY != 0) continue;
        const name = std.mem.sliceTo(&fd.cFileName, 0);
        const fp = core.path.join(full[0..core.path.max_len], dir, name) catch continue;
        full[fp.len] = 0;
        const file = full[0..fp.len :0];
        const bytes = recent.readSmall(file, data) orelse continue;
        var lib = (try readOne(a, bytes, name)) orelse continue;
        lib.file = try a.dupe(u16, fp);
        if (lib.folders.len == 0 and shell_fallback) {
            // 自己解析不出任何位置（或有解析不了的位置）：问 Shell
            var sh: std.ArrayList([]u16) = .empty;
            if (shellFolders(a, file, &sh)) {
                lib.folders = sh.items;
                lib.shell_fallback = true;
            }
        }
        try items.append(a, lib);
    }
    std.mem.sort(Lib, items.items, {}, struct {
        fn lt(_: void, x: Lib, y: Lib) bool {
            return core.natural.lessThan(x.label, y.label);
        }
    }.lt);
    out.items = items.items;
    return out;
}

/// 解析一个 .library-ms。有解析不了的位置时 `folders` 为空（调用方决定要不要问 Shell）。
pub fn readOne(a: Allocator, bytes: []const u8, file_name: []const u16) !?Lib {
    var tmp: std.heap.ArenaAllocator = .init(a);
    defer tmp.deinit();
    const ta = tmp.allocator();
    const desc = core.library.parse(ta, bytes) catch |e| switch (e) {
        error.OutOfMemory => return e,
        error.BadFormat => return null,
    };
    // 名字：资源串（“@shell32.dll,-34575”）交给 SHLoadIndirectString；没有就用文件名去掉扩展名
    var label: []u16 = undefined;
    const stem = file_name[0 .. std.mem.lastIndexOfScalar(u16, file_name, '.') orelse file_name.len];
    if (desc.name.len > 0) {
        const w = try std.unicode.utf8ToUtf16LeAllocZ(ta, desc.name);
        if (w[0] == '@') {
            var res: [260]u16 = undefined;
            label = if (SHLoadIndirectString(w, &res, res.len, null) >= 0)
                try a.dupe(u16, std.mem.sliceTo(&res, 0))
            else
                try a.dupe(u16, stem);
        } else label = try a.dupe(u16, w);
    } else label = try a.dupe(u16, stem);
    if (label.len == 0) label = try a.dupe(u16, stem);

    var folders: std.ArrayList([]u16) = .empty;
    var ok = true;
    for (desc.locations) |loc| {
        var buf: [core.path.max_len]u16 = undefined;
        const p = resolveUrl(ta, loc.url, &buf) orelse {
            ok = false;
            break;
        };
        const d = try a.dupe(u16, p);
        if (loc.default_save) try folders.insert(a, 0, d) else try folders.append(a, d);
    }
    return .{ .label = label, .file = &.{}, .folders = if (ok) folders.items else &.{}, .pinned = desc.pinned, .named = desc.name.len > 0 };
}

/// url → 真实路径：“knownfolder:{GUID}”或者绝对路径（可以带环境变量）。
fn resolveUrl(ta: Allocator, url: []const u8, buf: *[core.path.max_len]u16) ?[]const u16 {
    if (core.library.knownFolderGuid(url)) |g| {
        const bytes = core.library.parseGuid(g) orelse return null;
        const id: std.os.windows.GUID = .{
            .Data1 = std.mem.readInt(u32, bytes[0..4], .little),
            .Data2 = std.mem.readInt(u16, bytes[4..6], .little),
            .Data3 = std.mem.readInt(u16, bytes[6..8], .little),
            .Data4 = bytes[8..16].*,
        };
        return knownFolder(&id, buf);
    }
    const w = std.unicode.utf8ToUtf16LeAllocZ(ta, url) catch return null;
    const n = win32.ExpandEnvironmentStringsW(w, buf, buf.len);
    if (n == 0 or n > buf.len) return null;
    const p = buf[0 .. n - 1];
    if (core.path.kind(p) == null) return null;
    return p;
}

fn eqlNoCase(a: []const u16, b: []const u16) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| {
        const lx = if (x >= 'A' and x <= 'Z') x + 32 else x;
        const ly = if (y >= 'A' and y <= 'Z') y + 32 else y;
        if (lx != ly) return false;
    }
    return true;
}

extern "shell32" fn SHShowManageLibraryUI(item: *anyopaque, hwnd: ?win32.HWND, title: ?[*:0]const u16, instruction: ?[*:0]const u16, opts: u32) callconv(.winapi) i32;

/// 系统的“管理库”对话框（添加 / 删除位置、设默认保存位置；shobjidl.h SHShowManageLibraryUI，LMD_DEFAULT = 0）。
/// 模态，关掉才返回。调用线程要已经初始化过 COM。
pub fn showManageUI(file: [*:0]const u16, hwnd: win32.HWND) bool {
    var item_raw: ?*anyopaque = null;
    if (shell.SHCreateItemFromParsingName(file, null, &shell.IID_IShellItem, &item_raw) < 0) return false;
    defer com.release(@as(*Obj, @ptrCast(item_raw.?)));
    return SHShowManageLibraryUI(item_raw.?, hwnd, null, null, 0) >= 0;
}

// ---------------------------------------------------------------- IShellLibrary（退路和基准对照）

const CLSID_ShellLibrary = com.GUID.parse("{d9b3211d-e57f-4426-aaef-30a806add397}"); // shobjidl.h
const IID_IShellLibrary = com.GUID.parse("{11a66efa-382e-451a-9234-1e0e12ef3085}");
const IID_IShellItemArray = com.GUID.parse("{b63ea76d-1f85-456f-a19c-48159efa858b}");
const LFF_FORCEFILESYSTEM = 1;
const SIGDN_NORMALDISPLAY: u32 = 0; // shobjidl.h
const SIGDN_FILESYSPATH: u32 = 0x80058000;

const Obj = opaque {};

/// IShellLibrary：LoadLibraryFromItem 槽位 3、GetFolders 槽位 7；
/// IShellItemArray：GetCount 槽位 7、GetItemAt 槽位 8；IShellItem::GetDisplayName 槽位 5。调用线程要已经初始化过 COM。
pub fn shellFolders(a: Allocator, file: [*:0]const u16, out: *std.ArrayList([]u16)) bool {
    var item_raw: ?*anyopaque = null;
    if (shell.SHCreateItemFromParsingName(file, null, &shell.IID_IShellItem, &item_raw) < 0) return false;
    const item: *Obj = @ptrCast(item_raw.?);
    defer com.release(item);
    var lib_raw: ?*anyopaque = null;
    if (win32.CoCreateInstance(&CLSID_ShellLibrary, null, win32.CLSCTX_INPROC_SERVER, &IID_IShellLibrary, &lib_raw) < 0) return false;
    const lib: *Obj = @ptrCast(lib_raw.?);
    defer com.release(lib);
    const STGM_READ = 0;
    if (com.call(fn (*Obj, *Obj, u32) callconv(.winapi) i32, lib, 3, .{ item, STGM_READ }) < 0) return false;
    var arr_raw: ?*anyopaque = null;
    if (com.call(fn (*Obj, u32, *const com.GUID, *?*anyopaque) callconv(.winapi) i32, lib, 7, .{ LFF_FORCEFILESYSTEM, &IID_IShellItemArray, &arr_raw }) < 0) return false;
    const arr: *Obj = @ptrCast(arr_raw orelse return false);
    defer com.release(arr);
    var n: u32 = 0;
    if (com.call(fn (*Obj, *u32) callconv(.winapi) i32, arr, 7, .{&n}) < 0) return false;
    for (0..n) |i| {
        var it_raw: ?*anyopaque = null;
        if (com.call(fn (*Obj, u32, *?*anyopaque) callconv(.winapi) i32, arr, 8, .{ @as(u32, @intCast(i)), &it_raw }) < 0) continue;
        const it: *Obj = @ptrCast(it_raw orelse continue);
        defer com.release(it);
        const p = displayName(a, it, SIGDN_FILESYSPATH) orelse continue;
        out.append(a, p) catch return false;
    }
    return true;
}

/// 库的显示名字（Shell 的写法，基准对照用）。
pub fn shellLabel(a: Allocator, file: [*:0]const u16) ?[]u16 {
    var item_raw: ?*anyopaque = null;
    if (shell.SHCreateItemFromParsingName(file, null, &shell.IID_IShellItem, &item_raw) < 0) return null;
    const item: *Obj = @ptrCast(item_raw.?);
    defer com.release(item);
    return displayName(a, item, SIGDN_NORMALDISPLAY);
}

fn displayName(a: Allocator, it: *Obj, sigdn: u32) ?[]u16 {
    var name: ?[*:0]u16 = null;
    if (com.call(fn (*Obj, u32, *?[*:0]u16) callconv(.winapi) i32, it, 5, .{ sigdn, &name }) < 0) return null;
    defer win32.CoTaskMemFree(name);
    return a.dupe(u16, std.mem.span(name orelse return null)) catch null;
}
