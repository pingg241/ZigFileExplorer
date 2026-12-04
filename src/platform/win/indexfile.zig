//! 整卷索引存成文件、再映射回来（文件格式见 core/index.zig 的 Header / Layout / attach）。
//!
//! 为什么要映射：建完的索引写进文件以后，进程里就不再留一份堆上的拷贝；映射的页属于系统的文件缓存，
//! 内存紧张时系统直接丢掉（不用写页面文件），用到时再从缓存或磁盘读回来。下次启动直接载入、
//! 再读 USN 日志补上关掉期间的变化，不用再把整个 MFT 读一遍。
//! 映射是只读的（PAGE_READONLY + FILE_MAP_READ）。USN 日志要改前一段时，core/index.zig 的 Col 按页复制到堆上再改。
//! 不用系统的写时复制映射（PAGE_WRITECOPY）：CI 上量出来那样整个视图一映射就全部算进提交内存（私有内存），
//! 42 MB 的文件私有内存就多 42 MB，哪怕一页都没改。
//!
//! 文件放在 %LOCALAPPDATA%\zfe 下，只给 Administrators 和 SYSTEM 访问权限（D:P(A;;FA;;;BA)(A;;FA;;;SY)）：
//! 索引里有整卷所有文件名（包括别的用户的文件夹里的），而建索引本来就要管理员权限，不能让没提权的程序读到。
//!
//! 文档（learn.microsoft.com）：
//!   * CreateFileMappingW 的 PAGE_READONLY 要求文件句柄有 GENERIC_READ，MapViewOfFile 用 FILE_MAP_READ；
//!   * “映射的视图保持着对映射对象的引用”，所以映射以后文件句柄和映射句柄都可以马上关掉，只留视图；
//!   * CreateFile 打开已存在的文件时忽略 lpSecurityAttributes 里的安全描述符，所以先删再新建。
//! 常量按 Zig 自带 mingw-w64 的 winnt.h / memoryapi.h / sddl.h / knownfolders.h。

const std = @import("std");
const core = @import("core");
const win32 = @import("win32.zig");
const windows = std.os.windows;

const Index = core.index.Index;

extern "kernel32" fn CreateFileMappingW(windows.HANDLE, ?*anyopaque, u32, u32, u32, ?[*:0]const u16) callconv(.winapi) ?windows.HANDLE;
extern "kernel32" fn MapViewOfFile(windows.HANDLE, u32, u32, u32, usize) callconv(.winapi) ?[*]align(4096) const u8;
extern "kernel32" fn UnmapViewOfFile(*const anyopaque) callconv(.winapi) win32.BOOL;
extern "kernel32" fn LocalFree(?*anyopaque) callconv(.winapi) ?*anyopaque;
extern "advapi32" fn ConvertStringSecurityDescriptorToSecurityDescriptorW([*:0]const u16, u32, *?*anyopaque, ?*u32) callconv(.winapi) win32.BOOL;

const PAGE_READONLY = 0x02; // winnt.h
const FILE_MAP_READ = 0x4; // memoryapi.h：SECTION_MAP_READ
const FILE_SHARE_READ = 0x1;
const FILE_SHARE_DELETE = 0x4; // winnt.h
const CREATE_NEW = 1;
const GENERIC_WRITE: u32 = 0x40000000;
const FILE_ATTRIBUTE_NOT_CONTENT_INDEXED = 0x2000; // winnt.h：别让 Windows Search 去索引它
const SDDL_REVISION_1 = 1; // sddl.h
/// knownfolders.h：FOLDERID_LocalAppData = {F1B32785-6FBA-4FCF-9D55-7B8E7F157091}
const FOLDERID_LocalAppData: windows.GUID = .{ .Data1 = 0xf1b32785, .Data2 = 0x6fba, .Data3 = 0x4fcf, .Data4 = .{ 0x9d, 0x55, 0x7b, 0x8e, 0x7f, 0x15, 0x70, 0x91 } };

/// minwinbase.h 的 SECURITY_ATTRIBUTES
const SecurityAttributes = extern struct {
    len: u32 = @sizeOf(SecurityAttributes),
    sd: ?*anyopaque,
    inherit: win32.BOOL = .FALSE,
};

/// 映射着的索引文件。
pub const Mapped = struct {
    view: [*]align(4096) const u8,
    len: usize,

    pub fn bytes(m: Mapped) []align(4096) const u8 {
        return m.view[0..m.len];
    }

    pub fn close(m: Mapped) void {
        _ = UnmapViewOfFile(m.view);
    }
};

/// 打开并只读映射。文件太小或读不了返回 null。
pub fn map(path: [*:0]const u16) ?Mapped {
    const f = win32.CreateFileW(path, win32.GENERIC_READ, FILE_SHARE_READ | FILE_SHARE_DELETE, null, win32.OPEN_EXISTING, 0, null);
    if (f == win32.INVALID_HANDLE_VALUE) return null;
    defer windows.CloseHandle(f);
    var size: i64 = 0;
    if (!win32.GetFileSizeEx(f, &size).toBool() or size < @sizeOf(Index.Header) or size > std.math.maxInt(u32)) return null;
    const m = CreateFileMappingW(f, null, PAGE_READONLY, 0, 0, null) orelse return null;
    defer windows.CloseHandle(m);
    const v = MapViewOfFile(m, FILE_MAP_READ, 0, 0, 0) orelse return null;
    return .{ .view = v, .len = @intCast(size) };
}

/// 文件头（不映射整个文件，只读开头）。
pub fn peekHeader(path: [*:0]const u16) ?Index.Header {
    const f = win32.CreateFileW(path, win32.GENERIC_READ, FILE_SHARE_READ | FILE_SHARE_DELETE, null, win32.OPEN_EXISTING, 0, null);
    if (f == win32.INVALID_HANDLE_VALUE) return null;
    defer windows.CloseHandle(f);
    var buf: [@sizeOf(Index.Header)]u8 align(8) = undefined;
    var got: u32 = 0;
    if (!win32.ReadFile(f, &buf, buf.len, &got, null).toBool() or got != buf.len) return null;
    var h: Index.Header = undefined;
    @memcpy(std.mem.asBytes(&h), &buf);
    if (!std.mem.eql(u8, &h.magic, &Index.magic) or h.version != Index.file_version) return null;
    var size: i64 = 0;
    if (!win32.GetFileSizeEx(f, &size).toBool() or Index.Layout.of(h).total > size) return null;
    return h;
}

fn writeAll(f: windows.HANDLE, data: []const u8) bool {
    var rest = data;
    while (rest.len > 0) {
        const n: u32 = @intCast(@min(rest.len, 64 << 20));
        var wrote: u32 = 0;
        if (!win32.WriteFile(f, rest.ptr, n, &wrote, null).toBool() or wrote == 0) return false;
        rest = rest[wrote..];
    }
    return true;
}

/// 把索引（前一段）写成文件。已有同名文件先删掉（安全描述符只在新建时生效）。
pub fn save(path: [*:0]const u16, ix: *const Index, h: Index.Header) bool {
    const hdr, const parts = ix.fileParts(h);
    const l = Index.Layout.of(hdr);
    var sd: ?*anyopaque = null;
    if (!ConvertStringSecurityDescriptorToSecurityDescriptorW(std.unicode.utf8ToUtf16LeStringLiteral("D:P(A;;FA;;;BA)(A;;FA;;;SY)"), SDDL_REVISION_1, &sd, null).toBool()) return false;
    defer _ = LocalFree(sd);
    var sa: SecurityAttributes = .{ .sd = sd };
    _ = win32.DeleteFileW(path);
    const f = win32.CreateFileW(path, GENERIC_WRITE, 0, &sa, CREATE_NEW, FILE_ATTRIBUTE_NOT_CONTENT_INDEXED, null);
    if (f == win32.INVALID_HANDLE_VALUE) return false;
    var ok = true;
    defer {
        windows.CloseHandle(f);
        if (!ok) _ = win32.DeleteFileW(path);
    }
    const zeros: [8]u8 = @splat(0);
    var at: usize = @sizeOf(Index.Header);
    ok = writeAll(f, std.mem.asBytes(&hdr));
    const offs = [6]usize{ l.parent, l.meta, l.name, l.by_record, l.name_off, l.pool };
    for (parts, offs) |p, o| {
        if (!ok) break;
        ok = writeAll(f, zeros[0 .. o - at]) and writeAll(f, p);
        at = o + p.len;
    }
    return ok;
}

/// %LOCALAPPDATA%\zfe\index-<卷序列号>-<槽>.bin（目录不在就建）。
pub fn slotPath(buf: *[300]u16, serial: u32, slot: u1) ?[:0]u16 {
    var raw: ?[*:0]u16 = null;
    if (win32.SHGetKnownFolderPath(&FOLDERID_LocalAppData, 0, null, &raw) < 0) return null;
    defer win32.CoTaskMemFree(raw);
    const base = std.mem.span(raw orelse return null);
    var u8buf: [64]u8 = undefined;
    const dir_tail = std.unicode.utf8ToUtf16LeStringLiteral("\\zfe");
    if (base.len + dir_tail.len + 40 > buf.len) return null;
    @memcpy(buf[0..base.len], base);
    @memcpy(buf[base.len..][0..dir_tail.len], dir_tail);
    var n = base.len + dir_tail.len;
    buf[n] = 0;
    _ = win32.CreateDirectoryW(buf[0..n :0], null);
    const name = std.fmt.bufPrint(&u8buf, "\\index-{X:0>8}-{d}.bin", .{ serial, slot }) catch return null;
    for (name) |c| {
        buf[n] = c;
        n += 1;
    }
    buf[n] = 0;
    return buf[0..n :0];
}
