//! 解析库的描述文件（.library-ms，%AppData%\Microsoft\Windows\Libraries 下每个库一个）。
//!
//! 格式按微软的 Library Description Schema：
//!   https://learn.microsoft.com/en-us/windows/win32/shell/library-schema-entry
//!   https://learn.microsoft.com/en-us/windows/win32/shell/schema-library-searchconnectordescription
//! 根元素 libraryDescription 下：
//!   name             库的名字，可以是“@shell32.dll,-34575”这样的资源串
//!   iconReference    图标（“imageres.dll,-1002”）
//!   isLibraryPinned  是否显示在导航窗格
//!   searchConnectorDescriptionList / searchConnectorDescription（每个包含的文件夹一个）
//!     isDefaultSaveLocation  默认保存位置
//!     simpleLocation / url   文件夹，文档的例子是“knownfolder:{GUID}”
//!     simpleLocation / serialized  Shell 的二进制形式（这里不用）
//! 只用到上面几样，所以不做完整的 XML 解析：按标签名找，文本里的实体（&amp; 等）解码。
//! url 不是 knownfolder: 也不是绝对路径的，交给调用方退回 IShellLibrary（见 platform/win/libraries.zig）。

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Location = struct {
    /// 解码后的 url（UTF-8）
    url: []const u8,
    default_save: bool = false,
};

pub const Library = struct {
    name: []const u8 = "",
    icon: []const u8 = "",
    pinned: bool = false,
    locations: []Location = &.{},
};

pub const Error = error{ OutOfMemory, BadFormat };

/// 解析 .library-ms 的全部字节。返回的字符串都在 `arena` 里。
/// 文件可以是 UTF-8（可带 BOM）或 UTF-16 LE（带 BOM）。
pub fn parse(arena: Allocator, bytes_in: []const u8) Error!Library {
    var bytes = bytes_in;
    if (bytes.len >= 2 and bytes[0] == 0xFF and bytes[1] == 0xFE) {
        const n = (bytes.len - 2) / 2;
        const w = try arena.alloc(u16, n);
        for (w, 0..) |*c, i| c.* = std.mem.readInt(u16, bytes[2 + i * 2 ..][0..2], .little);
        bytes = std.unicode.utf16LeToUtf8Alloc(arena, w) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.BadFormat,
        };
    } else if (std.mem.startsWith(u8, bytes, "\xEF\xBB\xBF")) {
        bytes = bytes[3..];
    }
    const root = element(bytes, "libraryDescription") orelse return error.BadFormat;

    var lib: Library = .{};
    // 列表之前的部分才是库自己的属性（每个位置也可以有自己的 iconReference）
    const list = element(root, "searchConnectorDescriptionList");
    const head = if (list) |l| root[0 .. @intFromPtr(l.ptr) - @intFromPtr(root.ptr)] else root;
    if (element(head, "name")) |t| lib.name = try decode(arena, t);
    if (element(head, "iconReference")) |t| lib.icon = try decode(arena, t);
    if (element(head, "isLibraryPinned")) |t| lib.pinned = isTrue(t);

    var locs: std.ArrayList(Location) = .empty;
    var rest = list orelse "";
    while (elementSpan(rest, "searchConnectorDescription")) |sp| {
        rest = rest[sp.end..];
        const sc = sp.inner;
        const loc = element(sc, "simpleLocation") orelse continue;
        const url = element(loc, "url") orelse continue;
        const u = try decode(arena, url);
        if (u.len == 0) continue;
        const def = if (element(sc, "isDefaultSaveLocation")) |t| isTrue(t) else false;
        try locs.append(arena, .{ .url = u, .default_save = def });
    }
    lib.locations = locs.items;
    return lib;
}

/// 新建库时写进 .library-ms 的内容：没有 <name>（名字就是文件名），还没有包含任何文件夹。
/// 元素按 Library Description Schema（https://learn.microsoft.com/en-us/windows/win32/shell/schema-librarydescription）：
/// 根元素 libraryDescription，命名空间 http://schemas.microsoft.com/windows/2009/library（和微软示例一致），
/// iconReference 用和示例相同的 imageres.dll,-1002。
pub const new_library_xml =
    \\<?xml version="1.0" encoding="UTF-8"?>
    \\<libraryDescription xmlns="http://schemas.microsoft.com/windows/2009/library">
    \\  <version>1</version>
    \\  <isLibraryPinned>true</isLibraryPinned>
    \\  <iconReference>imageres.dll,-1002</iconReference>
    \\  <searchConnectorDescriptionList>
    \\  </searchConnectorDescriptionList>
    \\</libraryDescription>
    \\
;

/// “knownfolder:{GUID}”里的 GUID（不带大括号以外的东西），不是这种写法返回 null。
pub fn knownFolderGuid(url: []const u8) ?[]const u8 {
    const prefix = "knownfolder:";
    if (url.len < prefix.len or !std.ascii.eqlIgnoreCase(url[0..prefix.len], prefix)) return null;
    const g = std.mem.trim(u8, url[prefix.len..], " \t");
    if (g.len != 38 or g[0] != '{' or g[37] != '}') return null;
    return g;
}

/// 把“{xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx}”解析成 GUID 的 16 个字节（Windows 的内存布局）。
pub fn parseGuid(g: []const u8) ?[16]u8 {
    if (g.len != 38 or g[0] != '{' or g[37] != '}') return null;
    const s = g[1..37];
    if (s[8] != '-' or s[13] != '-' or s[18] != '-' or s[23] != '-') return null;
    const d1 = std.fmt.parseInt(u32, s[0..8], 16) catch return null;
    const d2 = std.fmt.parseInt(u16, s[9..13], 16) catch return null;
    const d3 = std.fmt.parseInt(u16, s[14..18], 16) catch return null;
    var out: [16]u8 = undefined;
    std.mem.writeInt(u32, out[0..4], d1, .little);
    std.mem.writeInt(u16, out[4..6], d2, .little);
    std.mem.writeInt(u16, out[6..8], d3, .little);
    const tail = [_][]const u8{ s[19..21], s[21..23], s[24..26], s[26..28], s[28..30], s[30..32], s[32..34], s[34..36] };
    for (tail, 0..) |h, i| out[8 + i] = std.fmt.parseInt(u8, h, 16) catch return null;
    return out;
}

fn isTrue(t: []const u8) bool {
    const v = std.mem.trim(u8, t, " \t\r\n");
    return std.mem.eql(u8, v, "true") or std.mem.eql(u8, v, "1");
}

const Span = struct { inner: []const u8, end: usize };

/// 第一个 <tag ...>…</tag> 的内容。`<tag/>` 当作空内容。按完整的标签名匹配（<name> 不会匹配 <nameX>）。
fn element(s: []const u8, tag: []const u8) ?[]const u8 {
    return (elementSpan(s, tag) orelse return null).inner;
}

fn elementSpan(s: []const u8, tag: []const u8) ?Span {
    var i: usize = 0;
    while (std.mem.indexOfScalarPos(u8, s, i, '<')) |lt| {
        i = lt + 1;
        if (!std.mem.startsWith(u8, s[i..], tag)) continue;
        const after = i + tag.len;
        if (after >= s.len) return null;
        const c = s[after];
        if (c != '>' and c != '/' and c != ' ' and c != '\t' and c != '\r' and c != '\n') continue;
        const gt = std.mem.indexOfScalarPos(u8, s, after, '>') orelse return null;
        if (s[gt - 1] == '/') return .{ .inner = s[gt + 1 .. gt + 1], .end = gt + 1 };
        const start = gt + 1;
        // 同名元素不会嵌套（这个格式里没有），找第一个结束标签就行
        var j = start;
        while (std.mem.indexOfPos(u8, s, j, "</")) |cl| {
            j = cl + 2;
            if (!std.mem.startsWith(u8, s[j..], tag)) continue;
            var k = j + tag.len;
            while (k < s.len and (s[k] == ' ' or s[k] == '\t' or s[k] == '\r' or s[k] == '\n')) k += 1;
            if (k < s.len and s[k] == '>') return .{ .inner = s[start..cl], .end = k + 1 };
        }
        return null;
    }
    return null;
}

/// 去掉首尾空白，解码 XML 实体和 CDATA。
fn decode(arena: Allocator, raw: []const u8) Error![]const u8 {
    var t = std.mem.trim(u8, raw, " \t\r\n");
    if (std.mem.startsWith(u8, t, "<![CDATA[") and std.mem.endsWith(u8, t, "]]>")) return try arena.dupe(u8, t[9 .. t.len - 3]);
    if (std.mem.indexOfScalar(u8, t, '&') == null) return try arena.dupe(u8, t);
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < t.len) {
        if (t[i] != '&') {
            try out.append(arena, t[i]);
            i += 1;
            continue;
        }
        const semi = std.mem.indexOfScalarPos(u8, t, i, ';') orelse return error.BadFormat;
        const ent = t[i + 1 .. semi];
        i = semi + 1;
        if (std.mem.eql(u8, ent, "amp")) {
            try out.append(arena, '&');
        } else if (std.mem.eql(u8, ent, "lt")) {
            try out.append(arena, '<');
        } else if (std.mem.eql(u8, ent, "gt")) {
            try out.append(arena, '>');
        } else if (std.mem.eql(u8, ent, "quot")) {
            try out.append(arena, '"');
        } else if (std.mem.eql(u8, ent, "apos")) {
            try out.append(arena, '\'');
        } else if (ent.len > 1 and ent[0] == '#') {
            const cp = (if (ent[1] == 'x' or ent[1] == 'X')
                std.fmt.parseInt(u21, ent[2..], 16)
            else
                std.fmt.parseInt(u21, ent[1..], 10)) catch return error.BadFormat;
            var b: [4]u8 = undefined;
            const n = std.unicode.utf8Encode(cp, &b) catch return error.BadFormat;
            try out.appendSlice(arena, b[0..n]);
        } else return error.BadFormat;
    }
    return out.items;
}

test "解析库描述文件" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const xml =
        \\<?xml version="1.0" encoding="UTF-8"?>
        \\<libraryDescription xmlns="http://schemas.microsoft.com/windows/2009/library">
        \\  <name>@shell32.dll,-34575</name>
        \\  <ownerSID>S-1-5-21-1-2-3-1000</ownerSID>
        \\  <version>6</version>
        \\  <isLibraryPinned>true</isLibraryPinned>
        \\  <iconReference>imageres.dll,-1002</iconReference>
        \\  <templateInfo><folderType>{7d49d726-3c21-4f05-99aa-fdc2c9474656}</folderType></templateInfo>
        \\  <searchConnectorDescriptionList>
        \\    <searchConnectorDescription publisher="Microsoft" product="Windows">
        \\      <description>@shell32.dll,-34577</description>
        \\      <isDefaultSaveLocation>true</isDefaultSaveLocation>
        \\      <iconReference>x.dll,-1</iconReference>
        \\      <simpleLocation>
        \\        <url>knownfolder:{FDD39AD0-238F-46AF-ADB4-6C85480369C7}</url>
        \\        <serialized>MBAAAEAFCAAA</serialized>
        \\      </simpleLocation>
        \\    </searchConnectorDescription>
        \\    <searchConnectorDescription>
        \\      <isDefaultNonOwnerSaveLocation>true</isDefaultNonOwnerSaveLocation>
        \\      <simpleLocation><url>D:\资料 &amp; 备份</url></simpleLocation>
        \\    </searchConnectorDescription>
        \\    <searchConnectorDescription>
        \\      <simpleLocation><serialized>only</serialized></simpleLocation>
        \\    </searchConnectorDescription>
        \\  </searchConnectorDescriptionList>
        \\</libraryDescription>
    ;
    const lib = try parse(a, xml);
    try std.testing.expectEqualStrings("@shell32.dll,-34575", lib.name);
    try std.testing.expectEqualStrings("imageres.dll,-1002", lib.icon);
    try std.testing.expect(lib.pinned);
    try std.testing.expectEqual(@as(usize, 2), lib.locations.len);
    try std.testing.expect(lib.locations[0].default_save);
    try std.testing.expect(!lib.locations[1].default_save);
    try std.testing.expectEqualStrings("D:\\资料 & 备份", lib.locations[1].url);
    const g = knownFolderGuid(lib.locations[0].url).?;
    const b = parseGuid(g).?;
    // FOLDERID_Documents 的内存布局：Data1/2/3 小端
    try std.testing.expectEqualSlices(u8, &.{ 0xD0, 0x9A, 0xD3, 0xFD, 0x8F, 0x23, 0xAF, 0x46, 0xAD, 0xB4, 0x6C, 0x85, 0x48, 0x03, 0x69, 0xC7 }, &b);
    try std.testing.expectEqual(@as(?[]const u8, null), knownFolderGuid("C:\\x"));
}

test "库描述文件：UTF-16、BOM、实体、坏数据" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const xml = "<libraryDescription><name>A&#x4E2D;&#25991;</name><searchConnectorDescriptionList/></libraryDescription>";
    var w: [256]u8 = undefined;
    w[0] = 0xFF;
    w[1] = 0xFE;
    for (xml, 0..) |c, i| {
        w[2 + i * 2] = c;
        w[3 + i * 2] = 0;
    }
    const lib = try parse(a, w[0 .. 2 + xml.len * 2]);
    try std.testing.expectEqualStrings("A中文", lib.name);
    try std.testing.expectEqual(@as(usize, 0), lib.locations.len);

    const lib2 = try parse(a, "\xEF\xBB\xBF<libraryDescription><nameX>no</nameX><name>Ok</name></libraryDescription>");
    try std.testing.expectEqualStrings("Ok", lib2.name);
    try std.testing.expectError(error.BadFormat, parse(a, "<foo/>"));
    try std.testing.expectError(error.BadFormat, parse(a, "<libraryDescription><name>a &bogus; b</name></libraryDescription>"));
    try std.testing.expectEqual(@as(?[16]u8, null), parseGuid("{zzzzzzzz-238F-46AF-ADB4-6C85480369C7}"));
}

test "新建库的描述文件能被自己读回来" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const lib = try parse(arena.allocator(), new_library_xml);
    try std.testing.expect(lib.pinned);
    try std.testing.expectEqualStrings("", lib.name);
    try std.testing.expectEqualStrings("imageres.dll,-1002", lib.icon);
    try std.testing.expectEqual(@as(usize, 0), lib.locations.len);
}
