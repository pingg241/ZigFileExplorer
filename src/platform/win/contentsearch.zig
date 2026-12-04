//! `content:` 筛选的读文件部分：打开文件（相对父目录句柄，不拼路径），分块读，块与块之间重叠，
//! 在字节里找（core/contentmatch.zig）。找到就停，不读完整个文件。
//!
//! 图片、音视频、压缩包、可执行文件不读（资源管理器的内容搜索靠 IFilter，这几类也没有文字可搜），
//! 超过 256 MiB 的文件也不读。
//!
//! 字不是直接存成文字的文档：
//!   * .docx .xlsx .pptx .odt 这类 zip + XML：映射进内存，解开正文 XML 去标签再找（core/officetext.zig）；
//!   * .pdf 和老的 .doc .xls .ppt、.rtf：交给系统里给这种文件注册的 IFilter（资源管理器、Windows 搜索
//!     也是这么取文字的；Windows 自带 .doc .xls .ppt 的，PDF 要装了 Acrobat、福昕之类带的筛选器才有），
//!     LoadIFilterEx 只要真注册了的筛选器，没有就退回直接读字节。IFilter 是 COM，搜索线程第一次用时
//!     进 MTA，搜完 `threadDone` 退出。

const std = @import("std");
const windows = std.os.windows;
const core = @import("core");
const win32 = @import("win32.zig");
const nt = @import("nt.zig");

pub const buf_size = 256 * 1024;
const max_file: u64 = 256 << 20;

extern "kernel32" fn WideCharToMultiByte(u32, u32, [*]const u16, i32, ?[*]u8, i32, ?[*:0]const u8, ?*i32) callconv(.winapi) i32;
extern "kernel32" fn GetACP() callconv(.winapi) u32;
extern "kernel32" fn GetFinalPathNameByHandleW(windows.HANDLE, [*]u16, u32, u32) callconv(.winapi) u32;
extern "kernel32" fn CreateFileMappingW(windows.HANDLE, ?*anyopaque, u32, u32, u32, ?[*:0]const u16) callconv(.winapi) ?windows.HANDLE;
extern "kernel32" fn MapViewOfFile(windows.HANDLE, u32, u32, u32, usize) callconv(.winapi) ?[*]const u8;
extern "kernel32" fn UnmapViewOfFile(*const anyopaque) callconv(.winapi) win32.BOOL;
const com = @import("com.zig");
const lazydll = @import("lazydll.zig");
const PAGE_READONLY = 0x02; // winnt.h
const FILE_MAP_READ = 0x0004; // memoryapi.h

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
    var ext_buf: [8]u8 = undefined;
    const ext = extOf(name_buf[0..name.len], &ext_buf);
    if (core.officetext.isZipXml(ext)) {
        if (zipXmlContains(h, nd)) |hit| return hit;
    } else if (usesFilter(ext)) {
        if (filterContains(h, nd, buf)) |hit| return hit;
    }
    return rawContains(h, nd, buf);
}

/// 扩展名（不带点，ASCII 小写；太长或不是 ASCII 返回空）。
fn extOf(name: []const u16, out: *[8]u8) []const u8 {
    const dot = std.mem.lastIndexOfScalar(u16, name, '.') orelse return "";
    const e = name[dot + 1 ..];
    if (e.len > out.len or std.mem.indexOfScalar(u16, e, '\\') != null) return "";
    for (e, 0..) |c, i| {
        if (c > 0x7f) return "";
        out[i] = std.ascii.toLower(@intCast(c));
    }
    return out[0..e.len];
}

/// 交给 IFilter 的扩展名。
fn usesFilter(ext: []const u8) bool {
    const exts = [_][]const u8{ "pdf", "doc", "dot", "xls", "xlt", "ppt", "pps", "pot", "rtf", "msg", "eml", "mht", "vsd", "pub", "one", "epub", "xps" };
    for (exts) |e| if (std.mem.eql(u8, ext, e)) return true;
    return false;
}

/// zip + XML 的文档：整个映射进内存，交给 core.officetext。不是 zip（扩展名对不上内容）返回 null。
fn zipXmlContains(h: windows.HANDLE, nd: *const core.contentmatch.Needles) ?bool {
    var size: i64 = 0;
    if (!win32.GetFileSizeEx(h, &size).toBool() or size <= 0 or size > max_file) return null;
    const map = CreateFileMappingW(h, null, PAGE_READONLY, 0, 0, null) orelse return null;
    defer windows.CloseHandle(map);
    const view = MapViewOfFile(map, FILE_MAP_READ, 0, 0, 0) orelse return null;
    defer _ = UnmapViewOfFile(view);
    return core.officetext.contains(std.heap.smp_allocator, view[0..@intCast(size)], nd);
}

// ---------------------------------------------------------------- IFilter（filter.h、filterr.h、ntquery.h）

const IID_IFilter: com.GUID = .{ .Data1 = 0x89bcb740, .Data2 = 0x6119, .Data3 = 0x101a, .Data4 = .{ 0xbc, 0xb7, 0x00, 0xdd, 0x01, 0x06, 0x55, 0xaf } };
const LIFF_LOAD_DEFINED_FILTER = 1; // 只要注册了的筛选器，不退回纯文本筛选器
const LoadIFilterEx = lazydll.Proc("query.dll", "LoadIFilterEx", *const fn ([*:0]const u16, u32, *const com.GUID, *?*anyopaque) callconv(.winapi) com.HRESULT);
/// IFILTER_INIT_CANON_PARAGRAPHS | HARD_LINE_BREAKS | CANON_HYPHENS | CANON_SPACES | APPLY_INDEX_ATTRIBUTES | INDEXING_ONLY
const init_flags: u32 = 0x1 | 0x2 | 0x4 | 0x8 | 0x10 | 0x40;
const CHUNK_TEXT = 1;
const FILTER_E_END_OF_CHUNKS: u32 = 0x80041700;
const FILTER_E_NO_MORE_TEXT: u32 = 0x80041701;
const FILTER_S_LAST_TEXT: u32 = 0x00041709;

/// STAT_CHUNK：idChunk、breakType、flags、locale、FULLPROPSPEC（GUID + PROPSPEC{ulKind, union 指针}）、
/// idChunkSource、cwcStartSource、cwcLenSource。
const StatChunk = extern struct {
    id: u32,
    break_type: u32,
    flags: u32,
    locale: u32,
    guid: com.GUID,
    kind: u32,
    prop: usize,
    source: u32,
    start: u32,
    len: u32,
};
comptime {
    std.debug.assert(@offsetOf(StatChunk, "prop") == 40 and @offsetOf(StatChunk, "source") == 48 and @sizeOf(StatChunk) == 64);
}

/// 这个线程有没有为 IFilter 进 COM：0 还没试，1 进了（要退），2 原来就在（或进不了）。
threadlocal var com_state: u8 = 0;

/// 搜索线程结束前调一下：用过 IFilter 就退出 COM。
pub fn threadDone() void {
    if (com_state == 1) win32.CoUninitialize();
    com_state = 0;
}

fn ensureCom() bool {
    if (com_state == 0) {
        const hr = win32.CoInitializeEx(null, 0); // COINIT_MULTITHREADED
        com_state = if (hr >= 0) 1 else 2;
        // RPC_E_CHANGED_MODE：线程已经在别的套间里，COM 照样能用
        if (hr < 0 and @as(u32, @bitCast(hr)) != 0x80010106) return false;
    }
    return true;
}

/// 用 IFilter 取文字找 `nd`。没有注册筛选器、或者筛选器打不开这个文件，返回 null。
fn filterContains(h: windows.HANDLE, nd: *const core.contentmatch.Needles, buf: []u8) ?bool {
    const load = LoadIFilterEx.get() orelse return null;
    var path: [core.path.max_len + 8]u16 = undefined;
    const n = GetFinalPathNameByHandleW(h, &path, path.len - 1, 0); // FILE_NAME_NORMALIZED | VOLUME_NAME_DOS：\\?\C:\...
    if (n == 0 or n >= path.len - 1) return null;
    path[n] = 0;
    var p: [:0]const u16 = path[0..n :0];
    // 短路径去掉 \\?\ 前缀（有的筛选器不认）；\\?\UNC\ 保留
    if (n < 260 and n > 6 and p[0] == '\\' and p[1] == '\\' and p[2] == '?' and p[3] == '\\' and p[5] == ':') p = p[4..];
    if (!ensureCom()) return null;
    var unk: ?*anyopaque = null;
    if (load(p.ptr, LIFF_LOAD_DEFINED_FILTER, &IID_IFilter, &unk) < 0 or unk == null) return null;
    const f = unk.?;
    defer com.release(f);
    var flags: u32 = 0;
    if (com.call(fn (*anyopaque, u32, u32, ?*const anyopaque, *u32) callconv(.winapi) com.HRESULT, f, 3, .{ init_flags, 0, null, &flags }) < 0) return null;
    const keep = nd.longest() - 1;
    const b = if (@intFromPtr(buf.ptr) & 1 != 0) buf[1..] else buf;
    const win: []u16 = @as([*]u16, @ptrCast(@alignCast(b.ptr)))[0 .. b.len / 2];
    var have: usize = 0; // win 开头是上一段末尾留下的字
    const keep_w = (keep + 1) / 2;
    var chunks: u32 = 0;
    while (chunks < 1_000_000) : (chunks += 1) {
        var st: StatChunk = undefined;
        const hr: u32 = @bitCast(com.call(fn (*anyopaque, *StatChunk) callconv(.winapi) com.HRESULT, f, 4, .{&st}));
        if (hr == FILTER_E_END_OF_CHUNKS) return false;
        if (hr & 0x80000000 != 0) return false; // 筛选器读不下去了：算没找到
        if (st.flags & CHUNK_TEXT == 0) continue;
        if (st.break_type != 0 and have < win.len) {
            win[have] = '\n';
            have += 1;
        }
        while (true) {
            if (win.len - have < 256) {
                const k = @min(keep_w, have);
                std.mem.copyForwards(u16, win[0..k], win[have - k .. have]);
                have = k;
            }
            var cnt: u32 = @intCast(win.len - have);
            const r: u32 = @bitCast(com.call(fn (*anyopaque, *u32, [*]u16) callconv(.winapi) com.HRESULT, f, 5, .{ &cnt, win[have..].ptr }));
            if (r & 0x80000000 != 0) break; // FILTER_E_NO_MORE_TEXT 或出错：这一段完了
            const start = have -| keep_w;
            have += @min(cnt, win.len - have);
            if (nd.findIn(std.mem.sliceAsBytes(win[start..have]))) return true;
            if (r == FILTER_S_LAST_TEXT) break;
        }
    }
    return false;
}

fn rawContains(h: windows.HANDLE, nd: *const core.contentmatch.Needles, buf: []u8) bool {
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
