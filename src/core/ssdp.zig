//! SSDP / UPnP（“网络”里的路由器、媒体设备、打印机等）：拼 M-SEARCH、解析回复、解析设备描述 XML。
//! 收发在 platform/win/netdiscover.zig。
//!
//! 依据：
//!   * UPnP Device Architecture 1.1，1.3.2 节：M-SEARCH 发到 239.255.255.250:1900，
//!     HOST 必须是 239.255.255.250:1900，MAN 必须是 "ssdp:discover"，MX 在 1 到 5 秒之间，
//!     ST 用 upnp:rootdevice 只找根设备；回复单播回到发请求的地址和端口；建议发不止一次。
//!     http://upnp.org/specs/arch/UPnP-arch-DeviceArchitecture-v1.1.pdf
//!   * nmap 的 nselib/upnp.lua：同样的 M-SEARCH（ST:upnp:rootdevice），回复里取 LOCATION / SERVER / USN（不分大小写），
//!     再按 LOCATION 取设备描述 XML，读 deviceType、friendlyName、manufacturer、modelName、UDN 等元素。
//!     https://svn.nmap.org/nmap/nselib/upnp.lua
//!   * presentationURL（设备自己的网页，资源管理器“查看设备网页”打开的就是它）和 URLBase 是设备描述里的标准元素；
//!     相对地址按 URLBase 解析，没有 URLBase 就按取描述用的 LOCATION 解析。

const std = @import("std");
const i18n = @import("i18n.zig");

pub const port = 1900;
pub const ipv4_group = [4]u8{ 239, 255, 255, 250 };

/// M-SEARCH：只找根设备，MX 1 秒（设备在 0..MX 秒里随机延迟后回）。
pub const search =
    "M-SEARCH * HTTP/1.1\r\n" ++
    "HOST: 239.255.255.250:1900\r\n" ++
    "MAN: \"ssdp:discover\"\r\n" ++
    "MX: 1\r\n" ++
    "ST: upnp:rootdevice\r\n" ++
    "\r\n";

pub const Response = struct {
    location: []const u8,
    /// USN 里的 uuid:…（去重用；没有就空）
    uuid: []const u8,
    server: []const u8,
};

/// 解析一条 M-SEARCH 回复（HTTP/1.1 200 OK + 头）。不是 200 或者没有 LOCATION 就是 null。
pub fn parseResponse(msg: []const u8) ?Response {
    var lines = std.mem.splitSequence(u8, msg, "\r\n");
    const first = lines.next() orelse return null;
    if (!std.ascii.startsWithIgnoreCase(first, "HTTP/1.") or std.mem.indexOf(u8, first, " 200") == null) return null;
    var r: Response = .{ .location = "", .uuid = "", .server = "" };
    while (lines.next()) |line| {
        if (line.len == 0) break;
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        const name = std.mem.trim(u8, line[0..colon], " \t");
        const value = std.mem.trim(u8, line[colon + 1 ..], " \t");
        if (std.ascii.eqlIgnoreCase(name, "LOCATION")) {
            r.location = value;
        } else if (std.ascii.eqlIgnoreCase(name, "SERVER")) {
            r.server = value;
        } else if (std.ascii.eqlIgnoreCase(name, "USN")) {
            // uuid:xxxx::upnp:rootdevice → uuid:xxxx
            const end = std.mem.indexOf(u8, value, "::") orelse value.len;
            if (std.ascii.startsWithIgnoreCase(value, "uuid:")) r.uuid = value[0..end];
        }
    }
    if (r.location.len == 0) return null;
    return r;
}

pub const Url = struct {
    /// 只支持 IPv4 字面地址（局域网设备的 LOCATION 都是这样；主机名的跳过，不去解析）
    ip: [4]u8,
    port: u16,
    /// 以 / 开头的路径（含查询串）
    path: []const u8,
};

/// 解析 http://a.b.c.d[:port]/path。
pub fn parseUrl(u: []const u8) ?Url {
    const prefix = "http://";
    if (!std.ascii.startsWithIgnoreCase(u, prefix)) return null;
    const rest = u[prefix.len..];
    const slash = std.mem.indexOfScalar(u8, rest, '/') orelse rest.len;
    const hostport = rest[0..slash];
    const path = if (slash < rest.len) rest[slash..] else "/";
    var host = hostport;
    var p: u16 = 80;
    if (std.mem.lastIndexOfScalar(u8, hostport, ':')) |c| {
        host = hostport[0..c];
        p = std.fmt.parseInt(u16, hostport[c + 1 ..], 10) catch return null;
    }
    var ip: [4]u8 = undefined;
    var it = std.mem.splitScalar(u8, host, '.');
    var n: usize = 0;
    while (it.next()) |part| : (n += 1) {
        if (n == 4) return null;
        ip[n] = std.fmt.parseInt(u8, part, 10) catch return null;
    }
    if (n != 4) return null;
    return .{ .ip = ip, .port = p, .path = path };
}

/// 设备描述里关心的几项（都指向 `xml`，XML 转义没解开；显示前用 `unescape`）。
pub const Description = struct {
    device_type: []const u8 = "",
    friendly_name: []const u8 = "",
    manufacturer: []const u8 = "",
    model_name: []const u8 = "",
    presentation_url: []const u8 = "",
    url_base: []const u8 = "",
};

/// 取根设备（第一个 <device>）的元素。嵌入设备（<deviceList> 里的）不看：
/// 根设备的元素都写在 <deviceList> 之前或之后，所以先把 <deviceList>…</deviceList> 那段跳过。
pub fn parseDescription(xml: []const u8) Description {
    var d: Description = .{};
    d.url_base = element(xml, "URLBase") orelse "";
    const dev_start = std.mem.indexOf(u8, xml, "<device>") orelse std.mem.indexOf(u8, xml, "<device ") orelse return d;
    var body = xml[dev_start..];
    // 去掉嵌入设备那段
    var own_buf: [2][]const u8 = .{ body, "" };
    if (std.mem.indexOf(u8, body, "<deviceList")) |a| {
        const close = "</deviceList>";
        if (std.mem.lastIndexOf(u8, body, close)) |b| {
            own_buf = .{ body[0..a], body[b + close.len ..] };
        } else body = body[0..a];
    }
    inline for (.{ .{ "device_type", "deviceType" }, .{ "friendly_name", "friendlyName" }, .{ "manufacturer", "manufacturer" }, .{ "model_name", "modelName" }, .{ "presentation_url", "presentationURL" } }) |f| {
        @field(d, f[0]) = element(own_buf[0], f[1]) orelse element(own_buf[1], f[1]) orelse "";
    }
    return d;
}

/// `<tag>文本</tag>` 里的文本（去掉首尾空白）；带属性的 `<tag attr="…">` 也认。
fn element(xml: []const u8, comptime tag: []const u8) ?[]const u8 {
    var from: usize = 0;
    while (std.mem.indexOfPos(u8, xml, from, "<" ++ tag)) |i| {
        const after = i + 1 + tag.len;
        if (after >= xml.len) return null;
        const c = xml[after];
        from = after;
        if (c != '>' and c != ' ' and c != '\t' and c != '\r' and c != '\n') continue; // <deviceTypeX> 之类
        const gt = std.mem.indexOfScalarPos(u8, xml, after, '>') orelse return null;
        if (xml[gt - 1] == '/') return ""; // <tag/>
        const end = std.mem.indexOfPos(u8, xml, gt + 1, "</" ++ tag) orelse return null;
        return std.mem.trim(u8, xml[gt + 1 .. end], " \t\r\n");
    }
    return null;
}

/// 解开 &amp; &lt; &gt; &quot; &apos; 和 &#NN; / &#xNN;（UTF-8 输出）。写不下就截断。
pub fn unescape(out: []u8, s: []const u8) []u8 {
    var o: usize = 0;
    var i: usize = 0;
    while (i < s.len) {
        var cp_buf: [4]u8 = undefined;
        var piece: []const u8 = s[i .. i + 1];
        var adv: usize = 1;
        if (s[i] == '&') if (std.mem.indexOfScalarPos(u8, s, i, ';')) |semi| if (semi - i <= 10) {
            const ent = s[i + 1 .. semi];
            const named: ?[]const u8 = if (std.mem.eql(u8, ent, "amp")) "&" else if (std.mem.eql(u8, ent, "lt")) "<" else if (std.mem.eql(u8, ent, "gt")) ">" else if (std.mem.eql(u8, ent, "quot")) "\"" else if (std.mem.eql(u8, ent, "apos")) "'" else null;
            if (named) |nm| {
                piece = nm;
                adv = semi - i + 1;
            } else if (ent.len > 1 and ent[0] == '#') {
                const cp = if (ent[1] == 'x' or ent[1] == 'X') std.fmt.parseInt(u21, ent[2..], 16) catch null else std.fmt.parseInt(u21, ent[1..], 10) catch null;
                if (cp) |v| if (std.unicode.utf8Encode(v, &cp_buf)) |n| {
                    piece = cp_buf[0..n];
                    adv = semi - i + 1;
                } else |_| {};
            }
        };
        if (o + piece.len > out.len) break;
        @memcpy(out[o..][0..piece.len], piece);
        o += piece.len;
        i += adv;
    }
    return out[0..o];
}

/// 把描述里的相对地址（presentationURL 常是“/”或“index.html”）变成绝对地址：
/// 已经是 http(s):// 的原样返回；否则按 `base`（URLBase，没有就是 LOCATION）解析。写不下返回 null。
pub fn resolve(out: []u8, base: []const u8, rel: []const u8) ?[]const u8 {
    if (std.ascii.startsWithIgnoreCase(rel, "http://") or std.ascii.startsWithIgnoreCase(rel, "https://")) return rel;
    const scheme_end = (std.mem.indexOf(u8, base, "://") orelse return null) + 3;
    const host_end = std.mem.indexOfScalarPos(u8, base, scheme_end, '/') orelse base.len;
    const prefix = if (rel.len > 0 and rel[0] == '/')
        base[0..host_end]
    else blk: {
        // 去掉 base 最后一段（文件名、查询串），留到最后一个 /
        const q = std.mem.indexOfAnyPos(u8, base, host_end, "?#") orelse base.len;
        const last = std.mem.lastIndexOfScalar(u8, base[0..q], '/') orelse break :blk base[0..host_end];
        if (last < host_end) break :blk base[0..host_end];
        break :blk base[0 .. last + 1];
    };
    const sep: []const u8 = if (rel.len == 0 or rel[0] == '/' or prefix[prefix.len - 1] == '/') "" else "/";
    return std.fmt.bufPrint(out, "{s}{s}{s}", .{ prefix, sep, rel }) catch null;
}

pub const Category = enum {
    media,
    infrastructure,
    printer,
    other,

    pub fn label(c: Category) []const u8 {
        return switch (c) {
            .media => i18n.t("媒体设备"),
            .infrastructure => i18n.t("网络基础设施"),
            .printer => i18n.t("打印机"),
            .other => i18n.t("其他设备"),
        };
    }
};

/// 按 deviceType 分类（urn:schemas-upnp-org:device:<类型>:<版本>），分法和资源管理器“网络”里的类别一致。
pub fn categoryOf(device_type: []const u8) Category {
    var it = std.mem.splitScalar(u8, device_type, ':');
    var kind: []const u8 = "";
    var n: usize = 0;
    while (it.next()) |part| : (n += 1) {
        if (n == 3) kind = part;
    }
    const media = [_][]const u8{ "MediaServer", "MediaRenderer", "TVDevice", "DigitalSecurityCamera" };
    const infra = [_][]const u8{ "InternetGatewayDevice", "WANDevice", "WANConnectionDevice", "LANDevice", "WLANAccessPointDevice" };
    for (media) |m| if (std.mem.eql(u8, kind, m)) return .media;
    for (infra) |m| if (std.mem.eql(u8, kind, m)) return .infrastructure;
    if (std.mem.eql(u8, kind, "Printer") or std.mem.eql(u8, kind, "PrinterBasic") or std.mem.eql(u8, kind, "PrinterEnhanced") or std.mem.eql(u8, kind, "Scanner")) return .printer;
    return .other;
}

/// HTTP 回复：取状态码和正文（处理 Transfer-Encoding: chunked）。正文解码写回 `buf` 前部，返回切片。
pub fn httpBody(buf: []u8) ?[]u8 {
    const head_end = std.mem.indexOf(u8, buf, "\r\n\r\n") orelse return null;
    const head = buf[0..head_end];
    var lines = std.mem.splitSequence(u8, head, "\r\n");
    const status = lines.next() orelse return null;
    if (!std.ascii.startsWithIgnoreCase(status, "HTTP/1.") or std.mem.indexOf(u8, status, " 200") == null) return null;
    var chunked = false;
    var length: ?usize = null;
    while (lines.next()) |line| {
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        const name = std.mem.trim(u8, line[0..colon], " \t");
        const value = std.mem.trim(u8, line[colon + 1 ..], " \t");
        if (std.ascii.eqlIgnoreCase(name, "Transfer-Encoding") and std.ascii.findIgnoreCase(value, "chunked") != null) chunked = true;
        if (std.ascii.eqlIgnoreCase(name, "Content-Length")) length = std.fmt.parseInt(usize, value, 10) catch null;
    }
    const body = buf[head_end + 4 ..];
    if (!chunked) return body[0..@min(body.len, length orelse body.len)];
    // chunked：<十六进制长度>[;扩展]\r\n<数据>\r\n … 0\r\n\r\n；就地往前搬
    var r: usize = 0;
    var w: usize = 0;
    while (r < body.len) {
        const le = std.mem.indexOfPos(u8, body, r, "\r\n") orelse break;
        const size_txt = std.mem.trim(u8, body[r..le][0 .. std.mem.indexOfScalar(u8, body[r..le], ';') orelse le - r], " \t");
        const size = std.fmt.parseInt(usize, size_txt, 16) catch break;
        if (size == 0) break;
        const start = le + 2;
        const n = @min(size, body.len - start);
        std.mem.copyForwards(u8, body[w..][0..n], body[start..][0..n]);
        w += n;
        r = start + n + 2;
    }
    return body[0..w];
}

const t = std.testing;

test "M-SEARCH 报文" {
    try t.expect(std.mem.startsWith(u8, search, "M-SEARCH * HTTP/1.1\r\n"));
    try t.expect(std.mem.indexOf(u8, search, "MAN: \"ssdp:discover\"\r\n") != null);
    try t.expect(std.mem.endsWith(u8, search, "\r\n\r\n"));
}

test "解析 M-SEARCH 回复" {
    const msg = "HTTP/1.1 200 OK\r\nCACHE-CONTROL: max-age=1800\r\nEXT:\r\nlocation: http://192.168.1.1:5000/rootDesc.xml\r\nSERVER: Linux/3.4 UPnP/1.1 MiniUPnPd/2.1\r\nST: upnp:rootdevice\r\nUSN: uuid:12345678-aaaa-bbbb-cccc-0123456789ab::upnp:rootdevice\r\n\r\n";
    const r = parseResponse(msg).?;
    try t.expectEqualStrings("http://192.168.1.1:5000/rootDesc.xml", r.location);
    try t.expectEqualStrings("uuid:12345678-aaaa-bbbb-cccc-0123456789ab", r.uuid);
    try t.expectEqualStrings("Linux/3.4 UPnP/1.1 MiniUPnPd/2.1", r.server);
    try t.expect(parseResponse("HTTP/1.1 404 Not Found\r\nLOCATION: http://x/\r\n\r\n") == null);
    try t.expect(parseResponse("NOTIFY * HTTP/1.1\r\nLOCATION: http://1.2.3.4/\r\n\r\n") == null);
}

test "解析 LOCATION" {
    const u = parseUrl("http://192.168.1.1:5000/rootDesc.xml?a=1").?;
    try t.expectEqual([4]u8{ 192, 168, 1, 1 }, u.ip);
    try t.expectEqual(@as(u16, 5000), u.port);
    try t.expectEqualStrings("/rootDesc.xml?a=1", u.path);
    const v = parseUrl("HTTP://10.0.0.2").?;
    try t.expectEqual(@as(u16, 80), v.port);
    try t.expectEqualStrings("/", v.path);
    try t.expect(parseUrl("http://router.local/desc.xml") == null);
    try t.expect(parseUrl("https://10.0.0.2/") == null);
}

test "设备描述：根设备的元素，跳过嵌入设备" {
    const xml =
        \\<?xml version="1.0"?>
        \\<root xmlns="urn:schemas-upnp-org:device-1-0">
        \\<specVersion><major>1</major><minor>0</minor></specVersion>
        \\<URLBase>http://192.168.1.1:5000</URLBase>
        \\<device>
        \\<deviceType>urn:schemas-upnp-org:device:InternetGatewayDevice:1</deviceType>
        \\<friendlyName>Tom &amp; Jerry&#x2019;s Router</friendlyName>
        \\<manufacturer>ACME</manufacturer>
        \\<deviceList><device><deviceType>urn:schemas-upnp-org:device:WANDevice:1</deviceType><friendlyName>WAN</friendlyName><presentationURL>/wan</presentationURL></device></deviceList>
        \\<modelName>R1</modelName>
        \\<presentationURL>/</presentationURL>
        \\</device>
        \\</root>
    ;
    const d = parseDescription(xml);
    try t.expectEqualStrings("urn:schemas-upnp-org:device:InternetGatewayDevice:1", d.device_type);
    var nb: [64]u8 = undefined;
    try t.expectEqualStrings("Tom & Jerry\u{2019}s Router", unescape(&nb, d.friendly_name));
    try t.expectEqualStrings("ACME", d.manufacturer);
    try t.expectEqualStrings("R1", d.model_name);
    try t.expectEqualStrings("/", d.presentation_url);
    try t.expectEqualStrings("http://192.168.1.1:5000", d.url_base);
    try t.expectEqual(Category.infrastructure, categoryOf(d.device_type));
    try t.expectEqual(Category.media, categoryOf("urn:schemas-upnp-org:device:MediaServer:1"));
    try t.expectEqual(Category.printer, categoryOf("urn:schemas-upnp-org:device:Printer:1"));
    try t.expectEqual(Category.other, categoryOf("urn:schemas-wifialliance-org:device:WFADevice:1"));
}

test "相对地址" {
    var b: [128]u8 = undefined;
    try t.expectEqualStrings("http://10.0.0.1:80/", resolve(&b, "http://10.0.0.1:80/desc/root.xml", "/").?);
    try t.expectEqualStrings("http://10.0.0.1:80/desc/index.html", resolve(&b, "http://10.0.0.1:80/desc/root.xml", "index.html").?);
    try t.expectEqualStrings("http://10.0.0.1:5000/ui", resolve(&b, "http://10.0.0.1:5000", "ui").?);
    try t.expectEqualStrings("https://x.y/z", resolve(&b, "http://10.0.0.1/", "https://x.y/z").?);
}

test "HTTP 正文：普通和 chunked" {
    var a = "HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\nhello trailing".*;
    try t.expectEqualStrings("hello", httpBody(&a).?);
    var c = "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n4\r\n<roo\r\n3;x=1\r\nt/>\r\n0\r\n\r\n".*;
    try t.expectEqualStrings("<root/>", httpBody(&c).?);
    var e = "HTTP/1.1 500 Oops\r\n\r\nx".*;
    try t.expect(httpBody(&e) == null);
}
