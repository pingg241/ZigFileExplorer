//! 读快捷方式（.lnk）指向哪里，按微软公开的格式规范 MS-SHLLINK 自己解析：
//! https://learn.microsoft.com/en-us/openspecs/windows_protocols/ms-shllink/16cb4ca1-9339-4d0c-a68d-bf1d6cc0f943
//!
//!   ShellLinkHeader（76 字节：HeaderSize = 0x4C，LinkCLSID，LinkFlags 在 0x14，FileAttributes 0x18，
//!                    CreationTime 0x1C，AccessTime 0x24，WriteTime 0x2C，FileSize 0x34）
//!   [LinkTargetIDList]  HasLinkTargetIDList 时：IDListSize (u16) + IDList，跳过
//!   [LinkInfo]          HasLinkInfo 时：
//!       LinkInfoSize, LinkInfoHeaderSize, LinkInfoFlags, VolumeIDOffset, LocalBasePathOffset,
//!       CommonNetworkRelativeLinkOffset, CommonPathSuffixOffset（都是 u32，相对 LinkInfo 开头），
//!       头 ≥ 0x24 时再有 LocalBasePathOffsetUnicode、CommonPathSuffixOffsetUnicode
//!       完整路径 = LocalBasePath 接上 CommonPathSuffix（规范原话，不加分隔符）；
//!       网络路径 = CommonNetworkRelativeLink 里的 NetName 加 `\` 接上 CommonPathSuffix
//!
//! 不带 Unicode 字段时字符串是系统代码页（ANSI），由调用者给的 `ansi` 函数转（Windows 上是
//! MultiByteToWideChar(CP_ACP)）。只有 IDList、没有 LinkInfo 的快捷方式（指向虚拟文件夹之类）
//! 返回 null，调用者可以退回 IShellLink。和 IShellLink::GetPath 的对比见基准第 26 节。

const std = @import("std");

pub const header_size = 0x4C;
const clsid = [16]u8{ 0x01, 0x14, 0x02, 0x00, 0x00, 0x00, 0x00, 0x00, 0xC0, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x46 };

const HasLinkTargetIDList = 0x1;
const HasLinkInfo = 0x2;
const ForceNoLinkInfo = 0x100;

const VolumeIDAndLocalBasePath = 0x1;
const CommonNetworkRelativeLinkAndPathSuffix = 0x2;

/// 系统代码页 → UTF-16。返回写进 `out` 的部分；转不了返回 null。
pub const AnsiFn = *const fn (s: []const u8, out: []u16) ?[]const u16;

pub const Target = struct {
    /// 指向的完整路径（写在调用者给的缓冲区里）
    path: []const u16,
    /// 头里记的目标属性、大小、修改时间（建快捷方式时目标的样子）
    attrs: u32,
    size: u32,
    write_time: i64,
};

fn rd32(d: []const u8, off: usize) ?u32 {
    if (off + 4 > d.len) return null;
    return std.mem.readInt(u32, d[off..][0..4], .little);
}

fn rd16(d: []const u8, off: usize) ?u16 {
    if (off + 2 > d.len) return null;
    return std.mem.readInt(u16, d[off..][0..2], .little);
}

/// 以 0 结尾的 ANSI 串（从 off 起，不超过 end）。
fn cstr(d: []const u8, off: usize, end: usize) ?[]const u8 {
    if (off >= end) return null;
    const z = std.mem.indexOfScalarPos(u8, d[0..end], off, 0) orelse return null;
    return d[off..z];
}

/// 以 0 结尾的 UTF-16 串（从 off 起，不超过 end）。按字节读，不要求对齐。
fn wstrLen(d: []const u8, off: usize, end: usize) ?usize {
    var i = off;
    while (i + 2 <= end) : (i += 2) {
        if (d[i] == 0 and d[i + 1] == 0) return (i - off) / 2;
    }
    return null;
}

fn appendW(out: []u16, n: *usize, d: []const u8, off: usize, chars: usize) bool {
    if (n.* + chars > out.len) return false;
    for (0..chars) |k| out[n.* + k] = std.mem.readInt(u16, d[off + 2 * k ..][0..2], .little);
    n.* += chars;
    return true;
}

fn appendAnsi(out: []u16, n: *usize, s: []const u8, ansi: AnsiFn) bool {
    if (s.len == 0) return true;
    const w = ansi(s, out[n.*..]) orelse return false;
    n.* += w.len;
    return true;
}

pub fn parse(d: []const u8, out: []u16, ansi: AnsiFn) ?Target {
    if (d.len < header_size or rd32(d, 0) != header_size) return null;
    if (!std.mem.eql(u8, d[4..20], &clsid)) return null;
    const flags = rd32(d, 0x14).?;
    var t: Target = .{
        .path = &.{},
        .attrs = rd32(d, 0x18).?,
        .size = rd32(d, 0x34).?,
        .write_time = @bitCast(std.mem.readInt(u64, d[0x2C..][0..8], .little)),
    };
    var pos: usize = header_size;
    if (flags & HasLinkTargetIDList != 0) {
        const n = rd16(d, pos) orelse return null;
        pos += 2 + n;
    }
    if (flags & HasLinkInfo == 0 or flags & ForceNoLinkInfo != 0) return null;
    const li = pos;
    const li_size = rd32(d, li) orelse return null;
    const li_end = li + li_size;
    if (li_size < 0x1C or li_end > d.len) return null;
    const hsize = rd32(d, li + 4).?;
    const lflags = rd32(d, li + 8).?;
    const base_off = rd32(d, li + 16).?;
    const net_off = rd32(d, li + 20).?;
    const suffix_off = rd32(d, li + 24).?;
    const unicode = hsize >= 0x24;
    const base_off_w = if (unicode) rd32(d, li + 28) orelse return null else 0;
    const suffix_off_w = if (unicode) rd32(d, li + 32) orelse return null else 0;

    var n: usize = 0;
    if (lflags & VolumeIDAndLocalBasePath != 0) {
        if (unicode and base_off_w != 0) {
            const len = wstrLen(d, li + base_off_w, li_end) orelse return null;
            if (!appendW(out, &n, d, li + base_off_w, len)) return null;
        } else {
            const s = cstr(d, li + base_off, li_end) orelse return null;
            if (!appendAnsi(out, &n, s, ansi)) return null;
        }
    } else if (lflags & CommonNetworkRelativeLinkAndPathSuffix != 0) {
        // CommonNetworkRelativeLink：Size, Flags, NetNameOffset, DeviceNameOffset, NetworkProviderType,
        // NetNameOffset > 0x14 时还有 NetNameOffsetUnicode
        const c = li + net_off;
        const net_name_off = rd32(d, c + 8) orelse return null;
        if (net_name_off > 0x14) {
            const w_off = rd32(d, c + 20) orelse return null;
            const len = wstrLen(d, c + w_off, li_end) orelse return null;
            if (!appendW(out, &n, d, c + w_off, len)) return null;
        } else {
            const s = cstr(d, c + net_name_off, li_end) orelse return null;
            if (!appendAnsi(out, &n, s, ansi)) return null;
        }
    } else return null;

    // CommonPathSuffix（本地路径时通常是空串）
    if (unicode and suffix_off_w != 0) {
        const len = wstrLen(d, li + suffix_off_w, li_end) orelse return null;
        if (len > 0 and lflags & VolumeIDAndLocalBasePath == 0) {
            if (n >= out.len) return null;
            out[n] = '\\';
            n += 1;
        }
        if (!appendW(out, &n, d, li + suffix_off_w, len)) return null;
    } else if (suffix_off != 0) {
        const s = cstr(d, li + suffix_off, li_end) orelse return null;
        if (s.len > 0 and lflags & VolumeIDAndLocalBasePath == 0) {
            if (n >= out.len) return null;
            out[n] = '\\';
            n += 1;
        }
        if (!appendAnsi(out, &n, s, ansi)) return null;
    }
    if (n == 0) return null;
    t.path = out[0..n];
    return t;
}

// ---------------------------------------------------------------- 测试

fn asciiOnly(s: []const u8, out: []u16) ?[]const u16 {
    if (s.len > out.len) return null;
    for (s, 0..) |c, i| {
        if (c >= 0x80) return null;
        out[i] = c;
    }
    return out[0..s.len];
}

const Builder = struct {
    buf: [1024]u8 = @splat(0),
    n: usize = 0,

    fn bytes(b: *Builder, s: []const u8) void {
        @memcpy(b.buf[b.n..][0..s.len], s);
        b.n += s.len;
    }
    fn int(b: *Builder, comptime T: type, v: T) void {
        std.mem.writeInt(T, b.buf[b.n..][0..@sizeOf(T)], v, .little);
        b.n += @sizeOf(T);
    }
    fn put32(b: *Builder, at: usize, v: u32) void {
        std.mem.writeInt(u32, b.buf[at..][0..4], v, .little);
    }
    fn wstr(b: *Builder, s: []const u16) void {
        for (s) |c| b.int(u16, c);
        b.int(u16, 0);
    }
    fn header(b: *Builder, flags: u32) void {
        b.int(u32, header_size);
        b.bytes(&clsid);
        b.int(u32, flags);
        b.int(u32, 0x20); // FileAttributes：ARCHIVE
        b.int(u64, 1); // CreationTime
        b.int(u64, 2); // AccessTime
        b.int(u64, 133_000_000_000_000_000); // WriteTime
        b.int(u32, 1234); // FileSize
        b.n = header_size;
    }
};

const L = std.unicode.utf8ToUtf16LeStringLiteral;

test "lnk：本地路径（ANSI，头 0x1C）" {
    var b: Builder = .{};
    b.header(HasLinkTargetIDList | HasLinkInfo | 0x80);
    b.int(u16, 4); // IDList 4 字节
    b.bytes(&.{ 0, 0, 0, 0 });
    const li = b.n;
    b.n += 0x1C;
    b.put32(li + 4, 0x1C);
    b.put32(li + 8, VolumeIDAndLocalBasePath);
    b.put32(li + 12, @intCast(b.n - li)); // VolumeID（内容不管）
    b.bytes(&.{ 0x10, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0x10, 0, 0, 0 });
    b.put32(li + 16, @intCast(b.n - li));
    b.bytes("C:\\Users\\me\\report.docx\x00");
    b.put32(li + 24, @intCast(b.n - li));
    b.bytes("\x00");
    b.put32(li, @intCast(b.n - li));
    var out: [260]u16 = undefined;
    const t = parse(b.buf[0..b.n], &out, asciiOnly).?;
    try std.testing.expectEqualSlices(u16, L("C:\\Users\\me\\report.docx"), t.path);
    try std.testing.expectEqual(@as(u32, 1234), t.size);
    try std.testing.expectEqual(@as(u32, 0x20), t.attrs);
    try std.testing.expectEqual(@as(i64, 133_000_000_000_000_000), t.write_time);
}

test "lnk：本地路径（Unicode，头 0x24，中文名）" {
    var b: Builder = .{};
    b.header(HasLinkInfo | 0x80);
    const li = b.n;
    b.n += 0x24;
    b.put32(li + 4, 0x24);
    b.put32(li + 8, VolumeIDAndLocalBasePath);
    b.put32(li + 16, @intCast(b.n - li));
    b.bytes("C:\\??\x00"); // ANSI 版本转不出来的样子
    b.put32(li + 24, @intCast(b.n - li));
    b.bytes("\x00");
    b.put32(li + 28, @intCast(b.n - li));
    b.wstr(L("D:\\资料\\年度报告.xlsx"));
    b.put32(li + 32, @intCast(b.n - li));
    b.wstr(&.{});
    b.put32(li, @intCast(b.n - li));
    var out: [260]u16 = undefined;
    const t = parse(b.buf[0..b.n], &out, asciiOnly).?;
    try std.testing.expectEqualSlices(u16, L("D:\\资料\\年度报告.xlsx"), t.path);
}

test "lnk：网络路径" {
    var b: Builder = .{};
    b.header(HasLinkInfo | 0x80);
    const li = b.n;
    b.n += 0x1C;
    b.put32(li + 4, 0x1C);
    b.put32(li + 8, CommonNetworkRelativeLinkAndPathSuffix);
    const c = b.n;
    b.put32(li + 20, @intCast(c - li));
    b.n += 0x14;
    b.put32(c + 8, 0x14); // NetNameOffset
    b.bytes("\\\\server\\share\x00");
    b.put32(c, @intCast(b.n - c));
    b.put32(li + 24, @intCast(b.n - li));
    b.bytes("docs\\a.txt\x00");
    b.put32(li, @intCast(b.n - li));
    var out: [260]u16 = undefined;
    const t = parse(b.buf[0..b.n], &out, asciiOnly).?;
    try std.testing.expectEqualSlices(u16, L("\\\\server\\share\\docs\\a.txt"), t.path);
}

test "lnk：没有 LinkInfo、坏数据" {
    var b: Builder = .{};
    b.header(HasLinkTargetIDList);
    b.int(u16, 0);
    var out: [260]u16 = undefined;
    try std.testing.expect(parse(b.buf[0..b.n], &out, asciiOnly) == null);
    try std.testing.expect(parse(b.buf[0..10], &out, asciiOnly) == null);
    // LinkInfoSize 越界
    var c: Builder = .{};
    c.header(HasLinkInfo);
    c.int(u32, 0xFFFF);
    try std.testing.expect(parse(c.buf[0 .. c.n + 8], &out, asciiOnly) == null);
}
