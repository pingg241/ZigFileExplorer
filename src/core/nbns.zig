//! NetBIOS 名称服务的“节点状态”查询（nbtstat -A 用的那个）：找只开了 NetBIOS、不回 WS-Discovery 的老机器
//! （Windows XP、老 NAS、Samba）。收发在 platform/win/netdiscover.zig。
//!
//! 依据：
//!   * RFC 1002 4.2.17 / 4.2.18：NODE STATUS REQUEST 的头是 R=0、OPCODE=0、QDCOUNT=1，问题名是
//!     压缩形式的 NetBIOS 名，QUESTION_TYPE = NBSTAT (0x0021)，QUESTION_CLASS = IN (0x0001)；
//!     回复 R=1、ANCOUNT=1，资源记录 RR_TYPE NBSTAT，后面是 NUM_NAMES、名字数组（名字 + 16 位 NAME_FLAGS，
//!     G 位是最高位，1 = 组名）、统计信息（第一项 UNIT_ID）。
//!     https://www.rfc-editor.org/rfc/rfc1002.html
//!   * 名字编码、字段宽度照 nmap 的 nselib/netbios.lua：“*”补 15 个 0 字节，每个字节拆成高低半字节各加 'A'，
//!     前面一个长度字节 0x20，后面 0 结尾；名字数 1 字节，每项 15 字节名字 + 1 字节后缀 + 2 字节标志；
//!     计算机名取后缀 0x00 的唯一名（标志最高位 0x8000 为 0），有 0x20（服务器服务，能列共享）更好。
//!     https://svn.nmap.org/nmap/nselib/netbios.lua
//!   * 端口 UDP 137（https://en.wikipedia.org/wiki/NetBIOS_over_TCP/IP）。

const std = @import("std");

pub const port = 137;

/// 节点状态查询“*”（50 字节）。
pub fn buildNodeStatus(out: *[50]u8, trn_id: u16) []u8 {
    std.mem.writeInt(u16, out[0..2], trn_id, .big);
    std.mem.writeInt(u16, out[2..4], 0, .big); // 标志
    std.mem.writeInt(u16, out[4..6], 1, .big); // QDCOUNT
    @memset(out[6..12], 0); // AN / NS / AR
    out[12] = 0x20;
    var name: [16]u8 = @splat(0);
    name[0] = '*';
    for (name, 0..) |b, i| {
        out[13 + i * 2] = 'A' + (b >> 4);
        out[13 + i * 2 + 1] = 'A' + (b & 0x0F);
    }
    out[45] = 0;
    std.mem.writeInt(u16, out[46..48], 0x0021, .big);
    std.mem.writeInt(u16, out[48..50], 0x0001, .big);
    return out;
}

pub const Status = struct {
    /// 计算机名（去掉末尾空格），指向回复报文
    name: []const u8,
    /// 有没有“服务器”服务（后缀 0x20）：有才能列出共享
    server: bool,
    /// 工作组 / 域（后缀 0x00 的组名），可能为空
    group: []const u8,
    /// 统计信息的前 6 字节（网卡地址），不够就是全 0
    mac: [6]u8,
};

/// 解析节点状态回复。不是对 `trn_id` 的回复或者格式不对就是 null。
pub fn parseNodeStatus(msg: []const u8, trn_id: u16) ?Status {
    if (msg.len < 12) return null;
    if (std.mem.readInt(u16, msg[0..2], .big) != trn_id) return null;
    const flags = std.mem.readInt(u16, msg[2..4], .big);
    if (flags & 0x8000 == 0 or flags & 0x000F != 0) return null; // 不是回复，或者 RCODE 非 0
    if (std.mem.readInt(u16, msg[6..8], .big) < 1) return null; // ANCOUNT
    // RR_NAME：一串标签（长度 + 内容）以 0 结尾，或者 0xC0 开头的压缩指针（2 字节）
    var p: usize = 12;
    while (true) {
        if (p >= msg.len) return null;
        const l = msg[p];
        if (l == 0) {
            p += 1;
            break;
        }
        if (l & 0xC0 == 0xC0) {
            p += 2;
            break;
        }
        p += 1 + l;
    }
    if (p + 11 > msg.len) return null;
    if (std.mem.readInt(u16, msg[p..][0..2], .big) != 0x0021) return null;
    p += 2 + 2 + 4; // 类型、类、TTL
    const rdlen = std.mem.readInt(u16, msg[p..][0..2], .big);
    p += 2;
    const rd_end = @min(msg.len, p + rdlen);
    if (p >= rd_end) return null;
    const n = msg[p];
    p += 1;
    var st: Status = .{ .name = "", .server = false, .group = "", .mac = @splat(0) };
    var workstation: []const u8 = "";
    var server_name: []const u8 = "";
    for (0..n) |_| {
        if (p + 18 > rd_end) return null;
        const nm = std.mem.trimEnd(u8, msg[p..][0..15], " \x00");
        const suffix = msg[p + 15];
        const nf = std.mem.readInt(u16, msg[p + 16 ..][0..2], .big);
        const group = nf & 0x8000 != 0;
        if (suffix == 0x00 and !group and workstation.len == 0) workstation = nm;
        if (suffix == 0x20 and !group and server_name.len == 0) server_name = nm;
        if (suffix == 0x00 and group and st.group.len == 0) st.group = nm;
        p += 18;
    }
    st.name = if (server_name.len > 0) server_name else workstation;
    st.server = server_name.len > 0;
    if (st.name.len == 0) return null;
    if (p + 6 <= rd_end) @memcpy(&st.mac, msg[p..][0..6]);
    return st;
}

const t = std.testing;

test "节点状态查询报文" {
    var b: [50]u8 = undefined;
    const q = buildNodeStatus(&b, 0x1337);
    try t.expectEqualSlices(u8, &.{ 0x13, 0x37, 0, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0x20 }, q[0..13]);
    try t.expectEqualStrings("CK", q[13..15]);
    for (q[15..45]) |c| try t.expectEqual(@as(u8, 'A'), c);
    try t.expectEqualSlices(u8, &.{ 0, 0, 0x21, 0, 1 }, q[45..50]);
}

test "解析节点状态回复" {
    var msg: [200]u8 = undefined;
    var w: usize = 0;
    const put = struct {
        fn f(m: []u8, pos: *usize, bytes: []const u8) void {
            @memcpy(m[pos.*..][0..bytes.len], bytes);
            pos.* += bytes.len;
        }
    }.f;
    put(&msg, &w, &.{ 0x13, 0x37, 0x84, 0x00, 0, 0, 0, 1, 0, 0, 0, 0 });
    put(&msg, &w, &.{0x20});
    put(&msg, &w, &([_]u8{ 'C', 'K' } ++ @as([30]u8, @splat('A'))));
    put(&msg, &w, &.{ 0, 0, 0x21, 0, 1, 0, 0, 0, 0 });
    const names = 3;
    put(&msg, &w, &.{ 0, @intCast(1 + names * 18 + 46), names });
    put(&msg, &w, "OLDBOX         " ++ [_]u8{ 0x00, 0x04, 0x00 });
    put(&msg, &w, "WORKGROUP      " ++ [_]u8{ 0x00, 0x84, 0x00 });
    put(&msg, &w, "OLDBOX         " ++ [_]u8{ 0x20, 0x04, 0x00 });
    put(&msg, &w, &.{ 0x00, 0x15, 0x5d, 0x01, 0x02, 0x03 });
    put(&msg, &w, &@as([40]u8, @splat(0)));
    const st = parseNodeStatus(msg[0..w], 0x1337).?;
    try t.expectEqualStrings("OLDBOX", st.name);
    try t.expect(st.server);
    try t.expectEqualStrings("WORKGROUP", st.group);
    try t.expectEqual([6]u8{ 0x00, 0x15, 0x5d, 0x01, 0x02, 0x03 }, st.mac);
    try t.expect(parseNodeStatus(msg[0..w], 0x1338) == null);
    try t.expect(parseNodeStatus(msg[0..30], 0x1337) == null);
}
