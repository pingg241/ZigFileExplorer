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
/// System.Rating：UInt32，1 ~ 99（propkey.h）
pub const PKEY_Rating: PROPERTYKEY = .{ .fmtid = GUID.parse("{64440492-4c8b-11d1-8b70-080036b11a03}"), .pid = 9 };
const IID_IPropertyStore = GUID.parse("{886d8eeb-8cf2-4446-8d02-cdba1dbdcf99}");

/// propsys.h GETPROPERTYSTOREFLAGS
const GPS_DEFAULT: u32 = 0x0;
const GPS_BESTEFFORT: u32 = 0x40;
const GPS_READWRITE: u32 = 0x2;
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
const VT_LPWSTR = 31;
const VT_VECTOR = 0x1000;

extern "shell32" fn SHGetPropertyStoreFromParsingName([*:0]const u16, ?*anyopaque, u32, *const GUID, *?*anyopaque) callconv(.winapi) HRESULT;
extern "propsys" fn PSFormatForDisplayAlloc(*const PROPERTYKEY, *const PROPVARIANT, u32, *?[*:0]u16) callconv(.winapi) HRESULT;
extern "ole32" fn PropVariantClear(*PROPVARIANT) callconv(.winapi) HRESULT;

pub const Want = packed struct(u8) {
    size: bool = false,
    duration: bool = false,
    authors: bool = false,
    title: bool = false,
    tags: bool = false,
    rating: bool = false,
    _: u2 = 0,

    pub fn text(w: Want) bool {
        return w.authors or w.title or w.tags or w.rating;
    }
};

pub const Props = struct {
    size: ?mi.Size = null,
    duration_ms: ?u64 = null,
    authors: ?[]u16 = null,
    title: ?[]u16 = null,
    tags: ?[]u16 = null,
    /// System.Rating（1 ~ 99；没有为 null）
    rating: ?u32 = null,
    /// 属性系统能打开这个文件（有属性处理程序），详细信息窗格据此显示可编辑的几行
    store: bool = false,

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
    if (want.rating) out.rating = if (s.number(&PKEY_Rating)) |r| @intCast(@min(r, 99)) else null;
    out.store = true;
}

// ---------------------------------------------------------------- 改属性

/// 详细信息窗格里改的一项。
pub const Edit = struct {
    what: enum { title, authors, tags, rating },
    /// 标题 / 作者 / 标记的文字（作者、标记用分号隔开多个）；空表示删掉
    text: []const u16 = &.{},
    /// 分级：0 表示删掉，1 ~ 99
    rating: u32 = 0,
};

/// 星数（0 ~ 5）和 System.Rating 的值互换：文档给的设值是 1 / 25 / 50 / 75 / 99，
/// 读的时候按区间 1–12 / 13–37 / 38–62 / 63–87 / 88–99 算星。
/// https://learn.microsoft.com/windows/win32/properties/props-system-rating
pub fn ratingOfStars(stars: u32) u32 {
    return switch (stars) {
        0 => 0,
        1 => 1,
        2 => 25,
        3 => 50,
        4 => 75,
        else => 99,
    };
}

pub fn starsOfRating(r: u32) u32 {
    if (r == 0) return 0;
    if (r <= 12) return 1;
    if (r <= 37) return 2;
    if (r <= 62) return 3;
    if (r <= 87) return 4;
    return 5;
}

test "分级和星数" {
    for (0..6) |n| try std.testing.expectEqual(@as(u32, @intCast(n)), starsOfRating(ratingOfStars(@intCast(n))));
    try std.testing.expectEqual(@as(u32, 3), starsOfRating(62));
    try std.testing.expectEqual(@as(u32, 4), starsOfRating(63));
}

/// 把 `text` 按分号拆成多个值（去掉首尾空格和空的），结果指向 `buf` 里以 0 结尾的副本。
pub fn splitValues(text: []const u16, buf: []u16, out: [][*:0]const u16) usize {
    var n: usize = 0;
    var used: usize = 0;
    var it = std.mem.splitScalar(u16, text, ';');
    while (it.next()) |raw| {
        const v = std.mem.trim(u16, raw, &.{ ' ', '\t' });
        if (v.len == 0 or n == out.len or used + v.len + 1 > buf.len) continue;
        @memcpy(buf[used..][0..v.len], v);
        buf[used + v.len] = 0;
        out[n] = @ptrCast(buf[used..].ptr);
        n += 1;
        used += v.len + 1;
    }
    return n;
}

test "按分号拆" {
    const L = std.unicode.utf8ToUtf16LeStringLiteral;
    var buf: [64]u16 = undefined;
    var out: [8][*:0]const u16 = undefined;
    const n = splitValues(L(" 旅行; 家人;;海边 "), &buf, &out);
    try std.testing.expectEqual(@as(usize, 3), n);
    try std.testing.expectEqualSlices(u16, L("家人"), std.mem.sliceTo(out[1], 0));
    try std.testing.expectEqualSlices(u16, L("海边"), std.mem.sliceTo(out[2], 0));
}

/// 写一项属性并提交（IPropertyStore::SetValue 6、Commit 7）。调用线程要先 CoInitializeEx。
/// 返回 HRESULT：属性处理程序不支持写（或文件只读）时是负数。
pub fn write(path: [*:0]const u16, e: Edit) HRESULT {
    var ps: ?*anyopaque = null;
    const hr_open = SHGetPropertyStoreFromParsingName(path, null, GPS_READWRITE, &IID_IPropertyStore, &ps);
    if (hr_open < 0) return hr_open;
    const store = ps orelse return E_FAIL;
    defer com.release(store);
    const key: *const PROPERTYKEY = switch (e.what) {
        .title => &PKEY_Title,
        .authors => &PKEY_Author,
        .tags => &PKEY_Keywords,
        .rating => &PKEY_Rating,
    };
    // 值指向这里的缓冲区，Commit 之后才离开作用域
    var v: PROPVARIANT = .{};
    var z: [1024]u16 = undefined;
    var many: [64][*:0]const u16 = undefined;
    switch (e.what) {
        .title => {
            const t = std.mem.trim(u16, e.text, &.{ ' ', '\t' });
            if (t.len > 0) {
                const n = @min(t.len, z.len - 1);
                @memcpy(z[0..n], t[0..n]);
                z[n] = 0;
                v.vt = VT_LPWSTR;
                v.data[0] = @intFromPtr(&z);
            }
        },
        .authors, .tags => {
            const n = splitValues(e.text, &z, &many);
            if (n > 0) {
                // CALPWSTR：cElems（ULONG）在联合体开头，pElems 在 8 字节处
                v.vt = VT_VECTOR | VT_LPWSTR;
                v.data[0] = n;
                v.data[1] = @intFromPtr(&many);
            }
        },
        .rating => if (e.rating > 0) {
            v.vt = VT_UI4;
            v.data[0] = @min(e.rating, 99);
        },
    }
    const hr_set = com.call(fn (*anyopaque, *const PROPERTYKEY, *const PROPVARIANT) callconv(.winapi) HRESULT, store, 6, .{ key, &v });
    if (hr_set < 0) return hr_set;
    return com.call(fn (*anyopaque) callconv(.winapi) HRESULT, store, 7, .{});
}

const E_FAIL: HRESULT = @bitCast(@as(u32, 0x80004005));

/// 只有图片、音视频才去属性系统问尺寸 / 时长（文本、代码文件问了也是空，白白加载处理程序）。
fn isMediaLike(name: []const u16) bool {
    return switch (core.filetype.classify(name)) {
        .image, .video, .audio => true,
        else => false,
    };
}
