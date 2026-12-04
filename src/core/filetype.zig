//! 按扩展名把文件归到几大类，用于给图标上色。
//! 只看扩展名、不碰磁盘，也不调用 Shell：每帧只对可见行调用，开销是一次小写转换 + 一次编译期生成的查表。

const std = @import("std");

pub const Kind = enum {
    other,
    image,
    video,
    audio,
    archive,
    code,
    document,
    executable,
    text,
};

/// 编译期构建的完美查表（StaticStringMap 会按长度分桶，查找几乎不比较字符串）。
const map = std.StaticStringMap(Kind).initComptime(.{
    .{ "png", .image },      .{ "jpg", .image },      .{ "jpeg", .image },      .{ "gif", .image },
    .{ "bmp", .image },      .{ "webp", .image },     .{ "svg", .image },       .{ "ico", .image },
    .{ "tif", .image },      .{ "tiff", .image },     .{ "heic", .image },      .{ "avif", .image },
    .{ "psd", .image },      .{ "raw", .image },      .{ "mp4", .video },       .{ "mkv", .video },
    .{ "mov", .video },      .{ "avi", .video },      .{ "wmv", .video },       .{ "webm", .video },
    .{ "flv", .video },      .{ "m4v", .video },      .{ "ts", .video },        .{ "mp3", .audio },
    .{ "wav", .audio },      .{ "flac", .audio },     .{ "aac", .audio },       .{ "ogg", .audio },
    .{ "m4a", .audio },      .{ "wma", .audio },      .{ "opus", .audio },      .{ "zip", .archive },
    .{ "7z", .archive },     .{ "rar", .archive },    .{ "tar", .archive },     .{ "gz", .archive },
    .{ "xz", .archive },     .{ "zst", .archive },    .{ "bz2", .archive },     .{ "iso", .archive },
    .{ "cab", .archive },    .{ "zig", .code },       .{ "zon", .code },        .{ "c", .code },
    .{ "h", .code },         .{ "cpp", .code },       .{ "hpp", .code },        .{ "cc", .code },
    .{ "rs", .code },        .{ "go", .code },        .{ "py", .code },         .{ "js", .code },
    .{ "mjs", .code },       .{ "tsx", .code },       .{ "jsx", .code },        .{ "java", .code },
    .{ "kt", .code },        .{ "cs", .code },        .{ "swift", .code },      .{ "lua", .code },
    .{ "rb", .code },        .{ "php", .code },       .{ "sh", .code },         .{ "ps1", .code },
    .{ "html", .code },      .{ "css", .code },       .{ "json", .code },       .{ "toml", .code },
    .{ "yaml", .code },      .{ "yml", .code },       .{ "xml", .code },        .{ "sql", .code },

    .{ "pdf", .document },   .{ "doc", .document },   .{ "docx", .document },   .{ "xls", .document },
    .{ "xlsx", .document },  .{ "ppt", .document },   .{ "pptx", .document },   .{ "odt", .document },
    .{ "rtf", .document },   .{ "epub", .document },  .{ "csv", .document },    .{ "exe", .executable },
    .{ "msi", .executable }, .{ "bat", .executable }, .{ "cmd", .executable },  .{ "com", .executable },
    .{ "dll", .executable }, .{ "sys", .executable }, .{ "appx", .executable }, .{ "msix", .executable },

    .{ "txt", .text },       .{ "md", .text },        .{ "log", .text },        .{ "ini", .text },
    .{ "cfg", .text },       .{ "conf", .text },
});

const max_ext = 8;

/// `name` 是 UTF-16 文件名。没有扩展名、扩展名太长或含非 ASCII 字符都归为 .other。
pub fn classify(name: []const u16) Kind {
    const dot = std.mem.lastIndexOfScalar(u16, name, '.') orelse return .other;
    if (dot == 0) return .other; // ".gitignore" 这类隐藏文件没有扩展名
    const ext = name[dot + 1 ..];
    if (ext.len == 0 or ext.len > max_ext) return .other;
    var buf: [max_ext]u8 = undefined;
    for (ext, 0..) |c, i| {
        if (c >= 0x80) return .other;
        buf[i] = std.ascii.toLower(@intCast(c));
    }
    return map.get(buf[0..ext.len]) orelse .other;
}

// ---------------------------------------------------------------- 系统图标的缓存键

/// 这些类型的图标存在文件自身里（或由文件内容决定），必须按文件取；其余类型同一扩展名共用一个图标。
/// 清单对照资源管理器的行为：exe/ico/cur/ani 自带图标，lnk/url/appref-ms 指向别处的图标。
const per_file = std.StaticStringMap(void).initComptime(.{
    .{"exe"}, .{"lnk"}, .{"ico"}, .{"cur"}, .{"ani"}, .{"url"}, .{"scr"}, .{"msc"}, .{"cpl"}, .{"appref-ms"}, .{"website"},
});

pub const icon_ext_max = 32;

/// 图标按什么缓存。
pub const IconKey = union(enum) {
    /// 每个文件单独取（键是完整路径）
    per_file,
    /// 按小写扩展名（含点；没有扩展名时为空串）共用
    ext: []const u16,
};

/// 和 Windows 的 PathFindExtension 一致：最后一个点之后（".gitignore" 的扩展名是 ".gitignore"）。
pub fn iconKey(buf: *[icon_ext_max]u16, name: []const u16) IconKey {
    const dot = std.mem.lastIndexOfScalar(u16, name, '.') orelse return .{ .ext = buf[0..0] };
    const ext = name[dot..];
    if (ext.len > icon_ext_max) return .per_file; // 罕见：太长的扩展名不缓存，直接按文件取
    for (ext, 0..) |c, i| buf[i] = if (c >= 'A' and c <= 'Z') c + 32 else c;
    const lower = buf[0..ext.len];
    if (ext.len >= 2 and ext.len <= 10) {
        var a: [10]u8 = undefined;
        var ascii = true;
        for (lower[1..], 0..) |c, i| {
            if (c >= 0x80) {
                ascii = false;
                break;
            }
            a[i] = @intCast(c);
        }
        if (ascii and per_file.has(a[0 .. ext.len - 1])) return .per_file;
    }
    return .{ .ext = lower };
}

const L = std.unicode.utf8ToUtf16LeStringLiteral;

test iconKey {
    var b: [icon_ext_max]u16 = undefined;
    try std.testing.expectEqualSlices(u16, L(".jpg"), iconKey(&b, L("Photo.JPG")).ext);
    try std.testing.expectEqualSlices(u16, L(".gz"), iconKey(&b, L("a.tar.gz")).ext);
    try std.testing.expectEqualSlices(u16, L(""), iconKey(&b, L("README")).ext);
    try std.testing.expectEqualSlices(u16, L(".gitignore"), iconKey(&b, L(".gitignore")).ext);
    try std.testing.expect(iconKey(&b, L("Setup.EXE")) == .per_file);
    try std.testing.expect(iconKey(&b, L("快捷方式.lnk")) == .per_file);
    try std.testing.expect(iconKey(&b, L("x.Appref-MS")) == .per_file);
    try std.testing.expectEqualSlices(u16, L(".文档"), iconKey(&b, L("文件.文档")).ext);
}

test classify {
    try std.testing.expectEqual(Kind.image, classify(L("Photo.JPG")));
    try std.testing.expectEqual(Kind.archive, classify(L("a.tar.gz")));
    try std.testing.expectEqual(Kind.code, classify(L("build.zig")));
    try std.testing.expectEqual(Kind.other, classify(L(".gitignore")));
    try std.testing.expectEqual(Kind.other, classify(L("README")));
    try std.testing.expectEqual(Kind.other, classify(L("x.verylongextension")));
    try std.testing.expectEqual(Kind.other, classify(L("文件.文档")));
    try std.testing.expectEqual(Kind.executable, classify(L("setup.exe")));
}

/// 名字以 `.zip` 结尾（不分大小写）：资源管理器把这种文件当文件夹打开。
pub fn isZip(name: []const u16) bool {
    if (name.len < 4) return false;
    const e = name[name.len - 4 ..];
    return e[0] == '.' and (e[1] | 0x20) == 'z' and (e[2] | 0x20) == 'i' and (e[3] | 0x20) == 'p';
}

/// 当文件夹打开的压缩包：返回扩展名（含点）的长度，不是返回 null。
/// .zip，以及 tar 系列（.tar、.tgz、.tar.gz、.txz、.tar.xz、.tzst、.tar.zst，资源管理器 23H2 起也能打开）。
pub fn archiveExtLen(name: []const u16) ?usize {
    const exts = [_][]const u8{ ".tar.gz", ".tar.xz", ".tar.zst", ".zip", ".tar", ".7z", ".rar", ".tgz", ".txz", ".tzst" };
    inline for (exts) |e| {
        if (name.len > e.len and endsFold(name, e)) return e.len;
    }
    return null;
}

pub fn isArchive(name: []const u16) bool {
    return archiveExtLen(name) != null;
}

fn endsFold(name: []const u16, comptime suffix: []const u8) bool {
    const tail = name[name.len - suffix.len ..];
    for (tail, suffix) |c, s| {
        const lc: u16 = if (c >= 'A' and c <= 'Z') c + 32 else c;
        if (lc != s) return false;
    }
    return true;
}

test archiveExtLen {
    try std.testing.expectEqual(@as(?usize, 4), archiveExtLen(L("a.ZIP")));
    try std.testing.expectEqual(@as(?usize, 7), archiveExtLen(L("src.Tar.Gz")));
    try std.testing.expectEqual(@as(?usize, 8), archiveExtLen(L("x.tar.zst")));
    try std.testing.expectEqual(@as(?usize, 4), archiveExtLen(L("x.tgz")));
    try std.testing.expectEqual(@as(?usize, 4), archiveExtLen(L("pics.RAR")));
    try std.testing.expectEqual(@as(?usize, null), archiveExtLen(L("x.gz")));
    try std.testing.expectEqual(@as(?usize, null), archiveExtLen(L(".tar")));
}

test isZip {
    try std.testing.expect(isZip(L("C:\\a\\b.ZIP")));
    try std.testing.expect(!isZip(L("b.zipx")));
    try std.testing.expect(!isZip(L("zip")));
}
