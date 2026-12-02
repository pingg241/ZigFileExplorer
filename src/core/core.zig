//! 与平台无关的核心。这里的代码不调用任何系统 API，可以在任何主机上测试。

pub const natural = @import("natural.zig");
pub const path = @import("path.zig");
pub const entries = @import("entries.zig");
pub const dirinfo = @import("dirinfo.zig");
pub const format = @import("format.zig");
pub const filetype = @import("filetype.zig");
pub const search = @import("search.zig");
pub const searchfilter = @import("searchfilter.zig");
pub const contentmatch = @import("contentmatch.zig");
pub const groups = @import("groups.zig");
pub const textsniff = @import("textsniff.zig");
pub const index = @import("index.zig");
pub const pinyin = @import("pinyin.zig");
pub const zip = @import("zip.zig");
pub const tar = @import("tar.zig");
pub const lzma = @import("lzma.zig");
pub const sevenzip = @import("sevenzip.zig");
pub const xz = @import("xz.zig");
pub const crc32 = @import("crc32.zig");
pub const inflate = @import("inflate.zig");
pub const compare = @import("compare.zig");
pub const lnk = @import("lnk.zig");
pub const library = @import("library.zig");
pub const wsd = @import("wsd.zig");
pub const copyname = @import("copyname.zig");
pub const mediainfo = @import("mediainfo.zig");

test {
    _ = mediainfo;
    _ = natural;
    _ = path;
    _ = entries;
    _ = dirinfo;
    _ = format;
    _ = filetype;
    _ = search;
    _ = searchfilter;
    _ = contentmatch;
    _ = groups;
    _ = textsniff;
    _ = index;
    _ = pinyin;
    _ = zip;
    _ = tar;
    _ = lzma;
    _ = sevenzip;
    _ = xz;
    _ = crc32;
    _ = inflate;
    _ = compare;
    _ = lnk;
    _ = library;
    _ = wsd;
    _ = copyname;
}
