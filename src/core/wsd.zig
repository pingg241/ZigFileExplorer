//! WS-Discovery（Windows 的“网络发现”找局域网里的计算机用的协议）的报文：拼 Probe、解析 ProbeMatches。
//! 收发在 platform/win/netdiscover.zig。
//!
//! 依据：
//!   * 微软 WSDAPI 文档 Probe / ProbeMatches 报文：
//!     https://learn.microsoft.com/en-us/windows/win32/wsdapi/probe-message
//!     https://learn.microsoft.com/en-us/windows/win32/wsdapi/probematches-message
//!     https://learn.microsoft.com/en-us/windows/win32/wsdapi/inspecting-network-traces-for-udp-ws-discovery
//!     —— Probe 用 UDP 组播发到 3702 端口；Types 必须有、不能为空；ProbeMatches 单播回到发 Probe 的端口，
//!        RelatesTo 等于 Probe 的 MessageID，必须在 4 秒内回。
//!   * 组播地址 239.255.255.250 / FF02::C 和 http:// 形式的命名空间照 nmap 的 nselib/wsdd.lua
//!     （https://svn.nmap.org/nmap/nselib/wsdd.lua）。
//! Windows 计算机的 Types 里带 Computer（pub:Computer），打印机等别的设备没有。

const std = @import("std");

pub const port = 3702;
pub const ipv4_group = [4]u8{ 239, 255, 255, 250 };

/// 拼一个 Probe（查 wsdp:Device，Windows 计算机也是 Device）。`uuid` 是 36 个字符的小写 UUID。
pub fn buildProbe(out: []u8, uuid: []const u8) ![]u8 {
    return std.fmt.bufPrint(out,
        \\<?xml version="1.0" encoding="utf-8"?>
        \\<soap:Envelope xmlns:soap="http://www.w3.org/2003/05/soap-envelope" xmlns:wsa="http://schemas.xmlsoap.org/ws/2004/08/addressing" xmlns:wsd="http://schemas.xmlsoap.org/ws/2005/04/discovery" xmlns:wsdp="http://schemas.xmlsoap.org/ws/2006/02/devprof">
        \\<soap:Header><wsa:To>urn:schemas-xmlsoap-org:ws:2005:04:discovery</wsa:To><wsa:Action>http://schemas.xmlsoap.org/ws/2005/04/discovery/Probe</wsa:Action><wsa:MessageID>urn:uuid:{s}</wsa:MessageID></soap:Header>
        \\<soap:Body><wsd:Probe><wsd:Types>wsdp:Device</wsd:Types></wsd:Probe></soap:Body>
        \\</soap:Envelope>
    , .{uuid});
}

/// 16 个随机字节 → 版本 4 的 UUID 文本（8-4-4-4-12，小写）。
pub fn formatUuid(out: *[36]u8, bytes_in: [16]u8) []const u8 {
    var b = bytes_in;
    b[6] = (b[6] & 0x0F) | 0x40;
    b[8] = (b[8] & 0x3F) | 0x80;
    const hex = "0123456789abcdef";
    var o: usize = 0;
    for (b, 0..) |c, i| {
        if (i == 4 or i == 6 or i == 8 or i == 10) {
            out[o] = '-';
            o += 1;
        }
        out[o] = hex[c >> 4];
        out[o + 1] = hex[c & 15];
        o += 2;
    }
    return out;
}

pub const Match = struct {
    /// EndpointReference/Address（设备的固定标识，通常是 urn:uuid:…）
    endpoint: []const u8,
    types: []const u8,
    /// 空格分开的传输地址（http://IP:5357/…）
    xaddrs: []const u8,

    pub fn isComputer(m: Match) bool {
        var it = std.mem.tokenizeAny(u8, m.types, " \t\r\n");
        while (it.next()) |t| {
            const local = if (std.mem.lastIndexOfScalar(u8, t, ':')) |c| t[c + 1 ..] else t;
            if (std.mem.eql(u8, local, "Computer")) return true;
        }
        return false;
    }

    /// 第一个 XAddrs 里的主机（“http://192.168.1.5:5357/…” → “192.168.1.5”；IPv6 去掉方括号）。
    pub fn host(m: Match) ?[]const u8 {
        var it = std.mem.tokenizeAny(u8, m.xaddrs, " \t\r\n");
        const first = it.next() orelse return null;
        const s = std.mem.indexOf(u8, first, "://") orelse return null;
        var rest = first[s + 3 ..];
        if (rest.len > 0 and rest[0] == '[') {
            const e = std.mem.indexOfScalar(u8, rest, ']') orelse return null;
            return rest[1..e];
        }
        const e = std.mem.indexOfAny(u8, rest, ":/") orelse rest.len;
        rest = rest[0..e];
        return if (rest.len > 0) rest else null;
    }
};

pub const Reply = struct {
    relates_to: []const u8,
    body: []const u8,

    /// 依次取出每个 ProbeMatch。
    pub fn next(r: *Reply) ?Match {
        while (true) {
            const sp = findLocal(r.body, "ProbeMatch") orelse return null;
            r.body = r.body[sp.end..];
            const pm = sp.inner;
            const epr = findLocal(pm, "EndpointReference");
            const addr = if (epr) |e| findLocal(e.inner, "Address") else null;
            return .{
                .endpoint = trim(if (addr) |a| a.inner else ""),
                .types = trim(if (findLocal(pm, "Types")) |t| t.inner else ""),
                .xaddrs = trim(if (findLocal(pm, "XAddrs")) |x| x.inner else ""),
            };
        }
    }
};

/// 是不是回给 `uuid` 那个 Probe 的 ProbeMatches。不是就返回 null（别的报文、别人的 Probe 的回复）。
pub fn parseReply(bytes: []const u8, uuid: []const u8) ?Reply {
    const action = findLocal(bytes, "Action") orelse return null;
    if (!std.mem.endsWith(u8, trim(action.inner), "/ProbeMatches")) return null;
    const rel = findLocal(bytes, "RelatesTo") orelse return null;
    const rt = trim(rel.inner);
    if (!std.mem.endsWith(u8, rt, uuid)) return null;
    const body = findLocal(bytes, "Body") orelse return null;
    return .{ .relates_to = rt, .body = body.inner };
}

fn trim(s: []const u8) []const u8 {
    return std.mem.trim(u8, s, " \t\r\n");
}

const Span = struct { inner: []const u8, end: usize };

/// 第一个本地名是 `local` 的元素（前缀随意：<wsd:Types>、<d:Types>、<Types> 都算）。
/// <ProbeMatches> 不会被当成 <ProbeMatch>：本地名要完整匹配。
fn findLocal(s: []const u8, local: []const u8) ?Span {
    var i: usize = 0;
    while (std.mem.indexOfScalarPos(u8, s, i, '<')) |lt| {
        i = lt + 1;
        if (i >= s.len or s[i] == '/' or s[i] == '?' or s[i] == '!') continue;
        const name_end = std.mem.indexOfAnyPos(u8, s, i, " \t\r\n/>") orelse return null;
        const qname = s[i..name_end];
        const lname = if (std.mem.indexOfScalar(u8, qname, ':')) |c| qname[c + 1 ..] else qname;
        if (!std.mem.eql(u8, lname, local)) continue;
        const gt = std.mem.indexOfScalarPos(u8, s, name_end, '>') orelse return null;
        if (s[gt - 1] == '/') return .{ .inner = s[gt + 1 .. gt + 1], .end = gt + 1 };
        const start = gt + 1;
        // 结束标签：</ + 同样的限定名 + >
        var j = start;
        while (std.mem.indexOfPos(u8, s, j, "</")) |cl| {
            j = cl + 2;
            if (!std.mem.startsWith(u8, s[j..], qname)) continue;
            const k = j + qname.len;
            if (k < s.len and s[k] == '>') return .{ .inner = s[start..cl], .end = k + 1 };
        }
        return null;
    }
    return null;
}

test "拼 Probe" {
    var buf: [1024]u8 = undefined;
    var ub: [36]u8 = undefined;
    const u = formatUuid(&ub, @splat(0xAB));
    try std.testing.expectEqualStrings("abababab-abab-4bab-abab-abababababab", u);
    const p = try buildProbe(&buf, u);
    try std.testing.expect(std.mem.indexOf(u8, p, "<wsa:MessageID>urn:uuid:abababab-abab-4bab-abab-abababababab</wsa:MessageID>") != null);
    try std.testing.expect(std.mem.indexOf(u8, p, "<wsd:Types>wsdp:Device</wsd:Types>") != null);
}

test "解析 ProbeMatches" {
    const uuid = "29cf10da-5c41-4d55-b184-5ee15e38ce23";
    const msg =
        \\<?xml version="1.0" encoding="utf-8"?>
        \\<soap:Envelope xmlns:soap="http://www.w3.org/2003/05/soap-envelope" xmlns:wsa="http://schemas.xmlsoap.org/ws/2004/08/addressing" xmlns:wsd="http://schemas.xmlsoap.org/ws/2005/04/discovery" xmlns:wsdp="http://schemas.xmlsoap.org/ws/2006/02/devprof" xmlns:pub="http://schemas.microsoft.com/windows/pub/2005/07">
        \\<soap:Header>
        \\<wsa:To>http://schemas.xmlsoap.org/ws/2004/08/addressing/role/anonymous</wsa:To>
        \\<wsa:Action>http://schemas.xmlsoap.org/ws/2005/04/discovery/ProbeMatches</wsa:Action>
        \\<wsa:MessageID>urn:uuid:967d0036-fe69-40ad-8191-dd1fc8ef64ab</wsa:MessageID>
        \\<wsa:RelatesTo>urn:uuid:29cf10da-5c41-4d55-b184-5ee15e38ce23</wsa:RelatesTo>
        \\<wsd:AppSequence InstanceId="1" SequenceId="urn:uuid:369a7d7b-5f87-48a4-aa9a-189edf2a8772" MessageNumber="9"/>
        \\</soap:Header>
        \\<soap:Body><wsd:ProbeMatches>
        \\<wsd:ProbeMatch>
        \\<wsa:EndpointReference><wsa:Address>urn:uuid:37f86d35-e6ac-4241-964f-1d9ae46fb366</wsa:Address></wsa:EndpointReference>
        \\<wsd:Types>wsdp:Device pub:Computer</wsd:Types>
        \\<wsd:XAddrs>http://192.168.0.2:5357/37f86d35-e6ac-4241-964f-1d9ae46fb366</wsd:XAddrs>
        \\<wsd:MetadataVersion>2</wsd:MetadataVersion>
        \\</wsd:ProbeMatch>
        \\<wsd:ProbeMatch>
        \\<wsa:EndpointReference><wsa:Address>urn:uuid:printer</wsa:Address></wsa:EndpointReference>
        \\<wsd:Types>wsdp:Device wprt:PrintDeviceType</wsd:Types>
        \\<wsd:XAddrs>http://[fe80::1%254]:80/x http://10.0.0.9/x</wsd:XAddrs>
        \\</wsd:ProbeMatch>
        \\</wsd:ProbeMatches></soap:Body></soap:Envelope>
    ;
    var r = parseReply(msg, uuid).?;
    const a = r.next().?;
    try std.testing.expect(a.isComputer());
    try std.testing.expectEqualStrings("urn:uuid:37f86d35-e6ac-4241-964f-1d9ae46fb366", a.endpoint);
    try std.testing.expectEqualStrings("192.168.0.2", a.host().?);
    const b = r.next().?;
    try std.testing.expect(!b.isComputer());
    try std.testing.expectEqualStrings("fe80::1%254", b.host().?);
    try std.testing.expectEqual(@as(?Match, null), r.next());
    // 别人的 Probe 的回复、不是 ProbeMatches 的报文都不要
    try std.testing.expectEqual(@as(?Reply, null), parseReply(msg, "00000000-0000-4000-8000-000000000000"));
    try std.testing.expectEqual(@as(?Reply, null), parseReply("<a:Action>x/Hello</a:Action>", uuid));
}
