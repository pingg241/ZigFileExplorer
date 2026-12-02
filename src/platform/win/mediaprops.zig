//! 详细信息视图的 Shell 属性列（尺寸、时长、作者、标题、标记）取值。
//!
//! * 尺寸、时长：常见格式自己读文件头（core/mediainfo.zig），一个文件一次 CreateFileW + 一两次读；
//!   认不出的格式（HEIC、MKV、AVI、WMV……）再问属性系统。基准第 30 节对比两种做法的速度和结果。
//! * 作者、标题、标记：属性系统（各格式的属性处理程序：Office 文档、MP3 的 ID3、JPEG 的 XMP……）。
//!   SHGetPropertyStoreFromParsingName + IPropertyStore::GetValue，PSFormatForDisplayAlloc 转成
//!   资源管理器显示的样子（多个作者用分号隔开）。调用线程要先 CoInitializeEx。
//!
//! 文档：
//!   https://learn.microsoft.com/windows/win32/api/shobjidl_core/nf-shobjidl_core-shgetpropertystorefromparsingname
//!   https://learn.microsoft.com/windows/win32/api/propsys/nf-propsys-psformatfordisplayalloc
//!   GETPROPERTYSTOREFLAGS、PKEY_* 的值按 Zig 自带 mingw-w64 的 propsys.h / propkey.h。
//! IPropertyStore 槽位（含 IUnknown 的 3 个）：GetCount 3、GetAt 4、GetValue 5。

const std = @import("std");
const core = @import("core");
const com = @import("com.zig");
const win32 = @import("win32.zig");

const mi = core.mediainfo;
const GUID = com.GUID;
const HRESULT = com.HRESULT;

pub const PROPERTYKEY = extern struct { fmtid: GUID, pid: u32 };

const fmt_summary = GUID.parse("{f29f85e0-4ff9-1068-ab91-08002b27b3d9}");
const fmt_image = GUID.parse("{6444048f-4c8b-11d1-8b70-080036b11a03}");
const fmt_media = GUID.parse("{64440490-4c8b-11d1-8b70-080036b11a03}");
pub const PKEY_Title: PROPERTYKEY = .{ .fmtid = fmt_summary, .pid = 2 };
pub const PKEY_Author: PROPERTYKEY = .{ .fmtid = fmt_summary, .pid = 4 };
pub const PKEY_Keywords: PROPERTYKEY = .{ .fmtid = fmt_summary, .pid = 5 };
pub const PKEY_Image_HorizontalSize: PROPERTYKEY = .{ .fmtid = fmt_image, .pid = 3 };
pub const PKEY_Image_VerticalSize: PROPERTYKEY = .{ .fmtid = fmt_image, .pid = 4 };
pub const PKEY_Media_Duration: PROPERTYKEY = .{ .fmtid = fmt_media, .pid = 3 };
const IID_IPropertyStore = GUID.parse("{886d8eeb-8cf2-4446-8d02-cdba1dbdcf99}");

/// propsys.h GETPROPERTYSTOREFLAGS
const GPS_DEFAULT: u32 = 0x0;
const GPS_BESTEFFORT: u32 = 0x40;
/// PDFF_DEFAULT
const PDFF_DEFAULT: u32 = 0;

const PROPVARIANT = extern struct {
    vt: u16 = 0,
    r1: u16 = 0,
    r2: u16 = 0,
    r3: u16 = 0,
    data: [2]u64 = .{ 0, 0 },
};
comptime {
    if (@sizeOf(usize) == 8) std.debug.assert(@sizeOf(PROPVARIANT) == 24);
}
const VT_EMPTY = 0;
const VT_UI4 = 19;
const VT_UI8 = 21;

extern "shell32" fn SHGetPropertyStoreFromParsingName([*:0]const u16, ?*anyopaque, u32, *const GUID, *?*anyopaque) callconv(.winapi) HRESULT;
extern "propsys" fn PSFormatForDisplayAlloc(*const PROPERTYKEY, *const PROPVARIANT, u32, *?[*:0]u16) callconv(.winapi) HRESULT;
extern "ole32" fn PropVariantClear(*PROPVARIANT) callconv(.winapi) HRESULT;

pub const Want = packed struct(u8) {
    size: bool = false,
    duration: bool = false,
    authors: bool = false,
    title: bool = false,
    tags: bool = false,
    _: u3 = 0,

    pub fn text(w: Want) bool {
        return w.authors or w.title or w.tags;
    }
};

pub const Props = struct {
    size: ?mi.Size = null,
    duration_ms: ?u64 = null,
    authors: ?[]u16 = null,
    title: ?[]u16 = null,
    tags: ?[]u16 = null,

    pub fn deinit(p: *Props, gpa: std.mem.Allocator) void {
        inline for (.{ "authors", "title", "tags" }) |f| if (@field(p, f)) |s| gpa.free(s);
        p.* = .{};
    }
};

// ---------------------------------------------------------------- 自己读文件头

const FileSrc = struct {
    h: std.os.windows.HANDLE,

    fn readAt(ctx: *const anyopaque, off: u64, buf: []u8) usize {
        const f: *const FileSrc = @ptrCast(@alignCast(ctx));
        var ov: win32.OVERLAPPED = .{};
        ov.Offset = @truncate(off);
        ov.OffsetHigh = @truncate(off >> 32);
        var got: u32 = 0;
        if (!win32.ReadFile(f.h, buf.ptr, @intCast(@min(buf.len, std.math.maxInt(u32))), &got, &ov).toBool()) return 0;
        return got;
    }
};

/// 小写的扩展名（ASCII，不带点）；不是 ASCII 或太长返回空。
pub fn extOf(buf: *[8]u8, name: []const u16) []const u8 {
    const dot = std.mem.lastIndexOfScalar(u16, name, '.') orelse return buf[0..0];
    const e = name[dot + 1 ..];
    if (e.len == 0 or e.len > buf.len) return buf[0..0];
    for (e, 0..) |c, i| {
        if (c >= 128) return buf[0..0];
        buf[i] = std.ascii.toLower(@intCast(c));
    }
    return buf[0..e.len];
}

/// 自己读尺寸 / 时长。返回 false 表示这个格式这里不认识（要不要交给属性系统由调用方决定）。
pub fn readOwn(path: [*:0]const u16, ext: []const u8, want: Want, out: *Props) bool {
    const kind = mi.kindOf(ext) orelse return false;
    if (kind == .image and !want.size) return true;
    if (kind == .audio_video and !want.duration) return true;
    const h = win32.CreateFileW(path, win32.GENERIC_READ, win32.FILE_SHARE_ALL, null, win32.OPEN_EXISTING, 0, null);
    if (h == std.os.windows.INVALID_HANDLE_VALUE) return true; // 打不开：属性系统也打不开
    defer std.os.windows.CloseHandle(h);
    var size: i64 = 0;
    if (!win32.GetFileSizeEx(h, &size).toBool()) return true;
    var fs: FileSrc = .{ .h = h };
    const src: mi.Source = .{ .ctx = @ptrCast(&fs), .size = @intCast(size), .readAt = FileSrc.readAt };
    switch (kind) {
        .image => {
            out.size = mi.imageSize(src);
            return out.size != null;
        },
        .audio_video => {
            out.duration_ms = mi.durationMs(src, ext);
            return out.duration_ms != null;
        },
    }
}

// ---------------------------------------------------------------- 属性系统

pub const Store = struct {
    ps: *anyopaque,

    pub fn open(path: [*:0]const u16) ?Store {
        var ps: ?*anyopaque = null;
        if (SHGetPropertyStoreFromParsingName(path, null, GPS_BESTEFFORT, &IID_IPropertyStore, &ps) < 0 or ps == null) return null;
        return .{ .ps = ps.? };
    }

    pub fn close(s: Store) void {
        com.release(s.ps);
    }

    fn get(s: Store, key: *const PROPERTYKEY, v: *PROPVARIANT) bool {
        return com.call(fn (*anyopaque, *const PROPERTYKEY, *PROPVARIANT) callconv(.winapi) HRESULT, s.ps, 5, .{ key, v }) >= 0 and v.vt != VT_EMPTY;
    }

    pub fn number(s: Store, key: *const PROPERTYKEY) ?u64 {
        var v: PROPVARIANT = .{};
        defer _ = PropVariantClear(&v);
        if (!s.get(key, &v)) return null;
        return switch (v.vt) {
            VT_UI4 => @as(u32, @truncate(v.data[0])),
            VT_UI8 => v.data[0],
            else => null,
        };
    }

    /// 按资源管理器的样子格式化成文字（多值用“; ”隔开）。
    pub fn display(s: Store, gpa: std.mem.Allocator, key: *const PROPERTYKEY) ?[]u16 {
        var v: PROPVARIANT = .{};
        defer _ = PropVariantClear(&v);
        if (!s.get(key, &v)) return null;
        var text: ?[*:0]u16 = null;
        if (PSFormatForDisplayAlloc(key, &v, PDFF_DEFAULT, &text) < 0 or text == null) return null;
        defer win32.CoTaskMemFree(text);
        const t = std.mem.sliceTo(text.?, 0);
        if (t.len == 0) return null;
        return gpa.dupe(u16, t) catch null;
    }

    pub fn dims(s: Store) ?mi.Size {
        const w = s.number(&PKEY_Image_HorizontalSize) orelse return null;
        const h = s.number(&PKEY_Image_VerticalSize) orelse return null;
        return .{ .w = @intCast(w), .h = @intCast(h) };
    }

    pub fn durationMs(s: Store) ?u64 {
        const d = s.number(&PKEY_Media_Duration) orelse return null; // 100 ns
        return d / 10_000;
    }
};

/// 读一项：尺寸 / 时长先自己读，认不出来或要文字属性时再开属性系统（同一个 store 一起读）。
pub fn read(gpa: std.mem.Allocator, path: [*:0]const u16, name: []const u16, want: Want, out: *Props) void {
    var eb: [8]u8 = undefined;
    const ext = extOf(&eb, name);
    const own = readOwn(path, ext, want, out);
    const need_media = (want.size or want.duration) and !own and isMediaLike(name);
    if (!want.text() and !need_media) return;
    const s = Store.open(path) orelse return;
    defer s.close();
    if (need_media) {
        if (want.size and out.size == null) out.size = s.dims();
        if (want.duration and out.duration_ms == null) out.duration_ms = s.durationMs();
    }
    if (want.authors) out.authors = s.display(gpa, &PKEY_Author);
    if (want.title) out.title = s.display(gpa, &PKEY_Title);
    if (want.tags) out.tags = s.display(gpa, &PKEY_Keywords);
}

/// 只有图片、音视频才去属性系统问尺寸 / 时长（文本、代码文件问了也是空，白白加载处理程序）。
fn isMediaLike(name: []const u16) bool {
    return switch (core.filetype.classify(name)) {
        .image, .video, .audio => true,
        else => false,
    };
}
