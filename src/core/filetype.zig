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

const L = std.unicode.utf8ToUtf16LeStringLiteral;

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
