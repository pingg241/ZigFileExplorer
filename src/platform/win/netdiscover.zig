//! 找局域网里的计算机（导航窗格的“网络”）：自己发 WS-Discovery Probe（core/wsd.zig 拼报文、解析回复），
//! 每块网卡各往 239.255.255.250:3702 组播一次，收回单播的 ProbeMatches，留下 Types 里带 Computer 的；
//! 名字用 GetNameInfoW 从对方 IP 反查（DNS / LLMNR / NetBIOS 由系统决定），查不到就显示 IP。
//! 同一段等待时间里还做两件事（资源管理器的 Function Discovery 也查这几种）：
//!   * SSDP / UPnP（core/ssdp.zig）：每块网卡往 239.255.255.250:1900 组播 M-SEARCH，收回各设备的 LOCATION，
//!     再用自己写的小 HTTP 客户端取设备描述，得到名字、类别（媒体设备、网络基础设施、打印机……）和设备网页；
//!   * NetBIOS 节点状态（core/nbns.zig）：对本机所在网段（GetIpAddrTable 给的掩码，大于 /22 的只扫本机所在的 /24）
//!     逐个地址单播一个“*”查询（nbtstat -A 那个），找只开了 NetBIOS 的老机器（Windows XP、老 NAS、Samba）。
//! 资源管理器的“网络”文件夹（Function Discovery）对比见基准第 28 节。
//!
//! 套接字 API 的声明按 Zig 自带 mingw-w64 的 winsock2.h / ws2tcpip.h，常量按 ws2ipdef.h / winsock2.h。

const std = @import("std");
const core = @import("core");
const wsd = core.wsd;
const ssdp = core.ssdp;
const nbns = core.nbns;
const win32 = @import("win32.zig");
const lazydll = @import("lazydll.zig");

const Allocator = std.mem.Allocator;
const SOCKET = usize;
const INVALID_SOCKET: SOCKET = ~@as(SOCKET, 0);
const AF_INET = 2; // winsock2.h
const SOCK_DGRAM = 2;
const IPPROTO_UDP = 17;
const IPPROTO_IP = 0;
const SOL_SOCKET = 0xffff;
const SO_RCVTIMEO = 0x1006;
const IP_MULTICAST_IF = 9; // ws2ipdef.h
const NI_NAMEREQD = 0x04; // ws2tcpip.h
const SOCK_STREAM = 1;
const IPPROTO_TCP = 6;
const FIONBIO: i32 = @bitCast(@as(u32, 0x8004667E)); // _IOW('f',126,u_long)
const WSAEWOULDBLOCK = 10035; // winerror.h：WSABASEERR + 35

/// winsock2.h fd_set（FD_SETSIZE 默认 64）、timeval（long 在 Windows 上是 32 位）
const FdSet = extern struct { count: u32 = 0, array: [64]SOCKET = undefined };
const TimeVal = extern struct { sec: i32, usec: i32 };

/// iprtrmib.h MIB_IPADDRROW；dwAddr / dwMask 在内存里就是网络字节序的 4 个字节
const MibIpAddrRow = extern struct { addr: [4]u8, index: u32, mask: [4]u8, bcast: u32, reasm: u32, unused1: u16, wtype: u16 };
fn GetIpAddrTable(a0: ?*anyopaque, a1: *u32, a2: i32) u32 {
    const f = lazydll.Proc("iphlpapi.dll", "GetIpAddrTable", *const fn (?*anyopaque, *u32, i32) callconv(.winapi) u32).get() orelse return 50;
    return f(a0, a1, a2);
}

const SockaddrIn = extern struct {
    family: u16 = AF_INET,
    port: u16, // 网络字节序
    addr: [4]u8,
    zero: [8]u8 = @splat(0),
};

const AddrInfoW = extern struct {
    flags: i32,
    family: i32,
    socktype: i32,
    protocol: i32,
    addrlen: usize,
    canonname: ?[*:0]u16,
    addr: ?*SockaddrIn,
    next: ?*AddrInfoW,
};

fn WSAStartup(a0: u16, a1: *[512]u8) i32 {
    const f = lazydll.Proc("ws2_32.dll", "WSAStartup", *const fn (u16, *[512]u8) callconv(.winapi) i32).get() orelse return -1;
    return f(a0, a1);
}
fn socket(a0: i32, a1: i32, a2: i32) SOCKET {
    const f = lazydll.Proc("ws2_32.dll", "socket", *const fn (i32, i32, i32) callconv(.winapi) SOCKET).get() orelse return INVALID_SOCKET;
    return f(a0, a1, a2);
}
fn closesocket(a0: SOCKET) i32 {
    const f = lazydll.Proc("ws2_32.dll", "closesocket", *const fn (SOCKET) callconv(.winapi) i32).get() orelse return -1;
    return f(a0);
}
fn setsockopt(a0: SOCKET, a1: i32, a2: i32, a3: *const anyopaque, a4: i32) i32 {
    const f = lazydll.Proc("ws2_32.dll", "setsockopt", *const fn (SOCKET, i32, i32, *const anyopaque, i32) callconv(.winapi) i32).get() orelse return -1;
    return f(a0, a1, a2, a3, a4);
}
fn sendto(a0: SOCKET, a1: [*]const u8, a2: i32, a3: i32, a4: *const SockaddrIn, a5: i32) i32 {
    const f = lazydll.Proc("ws2_32.dll", "sendto", *const fn (SOCKET, [*]const u8, i32, i32, *const SockaddrIn, i32) callconv(.winapi) i32).get() orelse return -1;
    return f(a0, a1, a2, a3, a4, a5);
}
fn recvfrom(a0: SOCKET, a1: [*]u8, a2: i32, a3: i32, a4: *SockaddrIn, a5: *i32) i32 {
    const f = lazydll.Proc("ws2_32.dll", "recvfrom", *const fn (SOCKET, [*]u8, i32, i32, *SockaddrIn, *i32) callconv(.winapi) i32).get() orelse return -1;
    return f(a0, a1, a2, a3, a4, a5);
}
fn gethostname(a0: [*]u8, a1: i32) i32 {
    const f = lazydll.Proc("ws2_32.dll", "gethostname", *const fn ([*]u8, i32) callconv(.winapi) i32).get() orelse return -1;
    return f(a0, a1);
}
fn GetAddrInfoW(a0: ?[*:0]const u16, a1: ?[*:0]const u16, a2: ?*const AddrInfoW, a3: *?*AddrInfoW) i32 {
    const f = lazydll.Proc("ws2_32.dll", "GetAddrInfoW", *const fn (?[*:0]const u16, ?[*:0]const u16, ?*const AddrInfoW, *?*AddrInfoW) callconv(.winapi) i32).get() orelse return -1;
    return f(a0, a1, a2, a3);
}
fn FreeAddrInfoW(a0: ?*AddrInfoW) void {
    const f = lazydll.Proc("ws2_32.dll", "FreeAddrInfoW", *const fn (?*AddrInfoW) callconv(.winapi) void).get() orelse return;
    f(a0);
}
fn select(a0: i32, a1: ?*FdSet, a2: ?*FdSet, a3: ?*FdSet, a4: ?*const TimeVal) i32 {
    const f = lazydll.Proc("ws2_32.dll", "select", *const fn (i32, ?*FdSet, ?*FdSet, ?*FdSet, ?*const TimeVal) callconv(.winapi) i32).get() orelse return -1;
    return f(a0, a1, a2, a3, a4);
}
fn ioctlsocket(a0: SOCKET, a1: i32, a2: *u32) i32 {
    const f = lazydll.Proc("ws2_32.dll", "ioctlsocket", *const fn (SOCKET, i32, *u32) callconv(.winapi) i32).get() orelse return -1;
    return f(a0, a1, a2);
}
fn connect(a0: SOCKET, a1: *const SockaddrIn, a2: i32) i32 {
    const f = lazydll.Proc("ws2_32.dll", "connect", *const fn (SOCKET, *const SockaddrIn, i32) callconv(.winapi) i32).get() orelse return -1;
    return f(a0, a1, a2);
}
fn send(a0: SOCKET, a1: [*]const u8, a2: i32, a3: i32) i32 {
    const f = lazydll.Proc("ws2_32.dll", "send", *const fn (SOCKET, [*]const u8, i32, i32) callconv(.winapi) i32).get() orelse return -1;
    return f(a0, a1, a2, a3);
}
fn recv(a0: SOCKET, a1: [*]u8, a2: i32, a3: i32) i32 {
    const f = lazydll.Proc("ws2_32.dll", "recv", *const fn (SOCKET, [*]u8, i32, i32) callconv(.winapi) i32).get() orelse return -1;
    return f(a0, a1, a2, a3);
}
fn WSAGetLastError() i32 {
    const f = lazydll.Proc("ws2_32.dll", "WSAGetLastError", *const fn () callconv(.winapi) i32).get() orelse return 10093;
    return f();
}
fn GetNameInfoW(a0: *const SockaddrIn, a1: i32, a2: [*]u16, a3: u32, a4: ?[*]u16, a5: u32, a6: i32) i32 {
    const f = lazydll.Proc("ws2_32.dll", "GetNameInfoW", *const fn (*const SockaddrIn, i32, [*]u16, u32, ?[*]u16, u32, i32) callconv(.winapi) i32).get() orelse return -1;
    return f(a0, a1, a2, a3, a4, a5, a6);
}

pub const Computer = struct {
    /// 显示名（反查到的主机名第一段，大写；查不到就是 IP）
    name: []u16,
    /// IP 文本
    ip: []u16,
    /// WS-Discovery 的终结点地址（去重用；NetBIOS 找到的是空）
    endpoint: []u8,
    /// 只回了 NetBIOS（没回 WS-Discovery）
    netbios: bool = false,
};

/// UPnP 设备（SSDP 找到的根设备）
pub const Device = struct {
    /// 设备描述里的 friendlyName（取不到描述就是 SERVER 头或 IP）
    name: []u16,
    ip: []u16,
    category: ssdp.Category,
    /// 型号（制造商 + modelName），可能为空
    model: []u16,
    /// 设备网页（presentationURL 解析成的绝对地址），可能为空
    url: []u16,
};

pub const Result = struct {
    computers: std.ArrayList(Computer) = .empty,
    /// UPnP 设备
    devices: std.ArrayList(Device) = .empty,
    /// WS-Discovery 回复里不是计算机的设备（打印机等）
    other_devices: usize = 0,
    /// 各协议收到的回复数（基准报告用）
    wsd_replies: usize = 0,
    ssdp_replies: usize = 0,
    netbios_replies: usize = 0,
    /// NetBIOS 查询发了多少个地址
    netbios_probed: usize = 0,
    /// 取设备描述花的时间
    describe_ms: f64 = 0,
    /// 发 Probe 用了几块网卡
    interfaces: usize = 0,
    /// 等回复花的时间、反查名字花的时间
    wait_ms: f64 = 0,
    names_ms: f64 = 0,
};

/// 发 WS-Discovery Probe、SSDP M-SEARCH 和 NetBIOS 节点状态查询，等 `wait_ms` 毫秒收回复，
/// 再取 UPnP 设备描述、反查计算机名。字符串都在 `a` 里。
pub fn discover(a: Allocator, wait_ms: u32) !Result {
    var res: Result = .{};
    var wsa: [512]u8 align(8) = undefined;
    if (WSAStartup(0x0202, &wsa) != 0) return error.NetworkUnavailable;
    const s = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP);
    if (s == INVALID_SOCKET) return error.NetworkUnavailable;
    defer _ = closesocket(s);
    // SSDP 和 NetBIOS 各用一个套接字（失败就只做 WS-Discovery）
    const s_ssdp = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP);
    defer if (s_ssdp != INVALID_SOCKET) {
        _ = closesocket(s_ssdp);
    };
    const s_nb = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP);
    defer if (s_nb != INVALID_SOCKET) {
        _ = closesocket(s_nb);
    };

    var ub: [36]u8 = undefined;
    var rnd: [16]u8 = undefined;
    // 只用来认出回给自己的回复，不需要密码学强度：计时器读数 + 进程号做种子
    var prng: std.Random.DefaultPrng = .init(@as(u64, @bitCast(qpc())) ^ (@as(u64, std.os.windows.GetCurrentProcessId()) << 32));
    prng.random().bytes(&rnd);
    const uuid = wsd.formatUuid(&ub, rnd);
    const nb_id = prng.random().int(u16);
    var pbuf: [1024]u8 = undefined;
    const probe = try wsd.buildProbe(&pbuf, uuid);
    const group: SockaddrIn = .{ .port = std.mem.nativeToBig(u16, wsd.port), .addr = wsd.ipv4_group };
    const ssdp_group: SockaddrIn = .{ .port = std.mem.nativeToBig(u16, ssdp.port), .addr = ssdp.ipv4_group };

    // 每块网卡各发一次（组播默认只走一块网卡）；拿不到本机地址就按默认路由发
    var ifs: [16][4]u8 = undefined;
    const n_if = localIpv4(&ifs);
    res.interfaces = @max(n_if, 1);
    for (0..2) |_| { // UDP 会丢包，和 nmap 一样发两遍（UPnP 规范也建议 M-SEARCH 发不止一次）
        if (n_if == 0) {
            _ = sendto(s, probe.ptr, @intCast(probe.len), 0, &group, @sizeOf(SockaddrIn));
            if (s_ssdp != INVALID_SOCKET) _ = sendto(s_ssdp, ssdp.search.ptr, ssdp.search.len, 0, &ssdp_group, @sizeOf(SockaddrIn));
        } else for (ifs[0..n_if]) |ip| {
            _ = setsockopt(s, IPPROTO_IP, IP_MULTICAST_IF, &ip, 4);
            _ = sendto(s, probe.ptr, @intCast(probe.len), 0, &group, @sizeOf(SockaddrIn));
            if (s_ssdp != INVALID_SOCKET) {
                _ = setsockopt(s_ssdp, IPPROTO_IP, IP_MULTICAST_IF, &ip, 4);
                _ = sendto(s_ssdp, ssdp.search.ptr, ssdp.search.len, 0, &ssdp_group, @sizeOf(SockaddrIn));
            }
        }
    }
    if (s_nb != INVALID_SOCKET) res.netbios_probed = netbiosSweep(s_nb, nb_id);

    const t0 = qpc();
    var buf: [64 * 1024]u8 = undefined;
    var ips: std.ArrayList(SockaddrIn) = .empty;
    var nb_ips: std.ArrayList([4]u8) = .empty;
    var nb_names: std.ArrayList([]u16) = .empty;
    var locations: std.ArrayList(Pending) = .empty;
    while (true) {
        const left = @as(f64, @floatFromInt(wait_ms)) - msSince(t0);
        if (left <= 1) break;
        var rd: FdSet = .{};
        for ([_]SOCKET{ s, s_ssdp, s_nb }) |x| if (x != INVALID_SOCKET) {
            rd.array[rd.count] = x;
            rd.count += 1;
        };
        const ms: i32 = @intFromFloat(left);
        const tv: TimeVal = .{ .sec = @divTrunc(ms, 1000), .usec = @rem(ms, 1000) * 1000 };
        if (select(0, &rd, null, null, &tv) <= 0) continue; // 超时（下一轮 left 就不够了）
        for (rd.array[0..rd.count]) |x| {
            var from: SockaddrIn = undefined;
            var flen: i32 = @sizeOf(SockaddrIn);
            const got = recvfrom(x, &buf, buf.len, 0, &from, &flen);
            if (got <= 0) continue; // 截断的报文、ICMP 端口不可达（WSAECONNRESET）
            const msg = buf[0..@intCast(got)];
            if (x == s) {
                var reply = wsd.parseReply(msg, uuid) orelse continue;
                res.wsd_replies += 1;
                while (reply.next()) |m| {
                    if (!m.isComputer()) {
                        res.other_devices += 1;
                        continue;
                    }
                    if (m.endpoint.len > 0) {
                        var dup = false;
                        for (res.computers.items) |c| if (std.mem.eql(u8, c.endpoint, m.endpoint)) {
                            dup = true;
                        };
                        if (dup) continue;
                    }
                    try res.computers.append(a, .{
                        .name = &.{},
                        .ip = try ipText(a, from.addr),
                        .endpoint = try a.dupe(u8, m.endpoint),
                    });
                    try ips.append(a, from);
                }
            } else if (x == s_ssdp) {
                const r = ssdp.parseResponse(msg) orelse continue;
                res.ssdp_replies += 1;
                const u = ssdp.parseUrl(r.location) orelse continue;
                var dup = false;
                for (locations.items) |l| if ((r.uuid.len > 0 and std.mem.eql(u8, l.uuid, r.uuid)) or std.mem.eql(u8, l.location, r.location)) {
                    dup = true;
                };
                if (dup or locations.items.len >= max_devices) continue;
                try locations.append(a, .{ .location = try a.dupe(u8, r.location), .uuid = try a.dupe(u8, r.uuid), .server = try a.dupe(u8, r.server), .url = u, .from = from.addr });
            } else {
                const st = nbns.parseNodeStatus(msg, nb_id) orelse continue;
                res.netbios_replies += 1;
                var dup = false;
                for (nb_ips.items) |ip| if (std.mem.eql(u8, &ip, &from.addr)) {
                    dup = true;
                };
                if (dup) continue;
                try nb_ips.append(a, from.addr);
                try nb_names.append(a, try std.unicode.utf8ToUtf16LeAlloc(a, st.name));
            }
        }
    }
    res.wait_ms = msSince(t0);

    // UPnP 设备描述：每个设备一个线程并行取（各自 1.5 秒超时）
    const t2 = qpc();
    if (locations.items.len > 0) {
        var threads: [max_devices]?std.Thread = @splat(null);
        for (locations.items, 0..) |*l, i| threads[i] = std.Thread.spawn(.{ .stack_size = 256 * 1024 }, Pending.fetch, .{l}) catch null;
        for (locations.items, 0..) |*l, i| if (threads[i]) |th| th.join() else l.fetch();
        for (locations.items) |*l| try res.devices.append(a, try l.toDevice(a));
    }
    res.describe_ms = msSince(t2);

    const t1 = qpc();
    for (res.computers.items, ips.items) |*c, addr| {
        var name: [1025]u16 = undefined; // NI_MAXHOST
        var sa = addr;
        sa.port = 0;
        if (GetNameInfoW(&sa, @sizeOf(SockaddrIn), &name, name.len, null, 0, NI_NAMEREQD) == 0) {
            const full = std.mem.sliceTo(&name, 0);
            const first = full[0 .. std.mem.indexOfScalar(u16, full, '.') orelse full.len];
            if (first.len > 0) {
                c.name = try a.dupe(u16, first);
                for (c.name) |*ch| if (ch.* >= 'a' and ch.* <= 'z') {
                    ch.* -= 32;
                };
                continue;
            }
        }
        c.name = c.ip;
    }
    res.names_ms = msSince(t1);

    // NetBIOS 找到、WS-Discovery 没找到的（按 IP 和名字去重）。NetBIOS 名字本身就是计算机名，不用反查。
    // WS-Discovery 那边反查不到名字时显示的是 IP，这时用 NetBIOS 名字补上。
    outer: for (nb_ips.items, nb_names.items) |ip, nm| {
        const ip_txt = try ipText(a, ip);
        for (res.computers.items) |*c| {
            if (std.mem.eql(u16, c.ip, ip_txt)) {
                if (std.mem.eql(u16, c.name, c.ip)) c.name = nm;
                continue :outer;
            }
            if (eqlIgnoreCaseW(c.name, nm)) continue :outer;
        }
        try res.computers.append(a, .{ .name = nm, .ip = ip_txt, .endpoint = &.{}, .netbios = true });
    }
    return res;
}

const max_devices = 32;

/// 收到 SSDP 回复、还没取描述的设备。
const Pending = struct {
    location: []u8,
    uuid: []u8,
    server: []u8,
    url: ssdp.Url,
    from: [4]u8,
    /// 取到的描述正文（在 `body_buf` 里）
    body: []const u8 = "",
    body_buf: [64 * 1024]u8 = undefined,

    fn fetch(p: *Pending) void {
        p.body = httpGet(p.url, &p.body_buf, 1500) orelse "";
    }

    fn toDevice(p: *Pending, a: Allocator) !Device {
        const d = ssdp.parseDescription(p.body);
        var tmp: [512]u8 = undefined;
        const name8 = if (d.friendly_name.len > 0) ssdp.unescape(&tmp, d.friendly_name) else p.server;
        const ip = try ipText(a, p.from);
        const name = if (name8.len > 0) try utf16Lossy(a, name8) else ip;
        var mbuf: [256]u8 = undefined;
        var mt: [256]u8 = undefined;
        const model8 = std.fmt.bufPrint(&mt, "{s}{s}{s}", .{ ssdp.unescape(&mbuf, d.manufacturer), if (d.manufacturer.len > 0 and d.model_name.len > 0) " " else "", d.model_name }) catch "";
        var ubuf: [512]u8 = undefined;
        var rel_buf: [512]u8 = undefined;
        const base = if (d.url_base.len > 0) d.url_base else p.location;
        const url8: []const u8 = if (d.presentation_url.len > 0) ssdp.resolve(&ubuf, base, ssdp.unescape(&rel_buf, d.presentation_url)) orelse "" else "";
        return .{
            .name = name,
            .ip = ip,
            .category = ssdp.categoryOf(d.device_type),
            .model = try utf16Lossy(a, model8),
            // 只认 http(s)：这个地址会交给默认浏览器打开
            .url = if (std.ascii.startsWithIgnoreCase(url8, "http://") or std.ascii.startsWithIgnoreCase(url8, "https://")) try utf16Lossy(a, url8) else &.{},
        };
    }
};

/// 最简单的 HTTP/1.1 GET（设备描述都在局域网里、是明文 http）：非阻塞 connect + select 限时，
/// 读到对方关连接或缓冲区满，返回解出来的正文。
fn httpGet(u: ssdp.Url, buf: []u8, timeout_ms: i32) ?[]const u8 {
    const t = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP);
    if (t == INVALID_SOCKET) return null;
    defer _ = closesocket(t);
    var nb: u32 = 1;
    _ = ioctlsocket(t, FIONBIO, &nb);
    const sa: SockaddrIn = .{ .port = std.mem.nativeToBig(u16, u.port), .addr = u.ip };
    if (connect(t, &sa, @sizeOf(SockaddrIn)) != 0 and WSAGetLastError() != WSAEWOULDBLOCK) return null;
    var wr: FdSet = .{};
    wr.array[0] = t;
    wr.count = 1;
    const tv: TimeVal = .{ .sec = @divTrunc(timeout_ms, 1000), .usec = @rem(timeout_ms, 1000) * 1000 };
    if (select(0, null, &wr, null, &tv) != 1) return null;
    nb = 0;
    _ = ioctlsocket(t, FIONBIO, &nb);
    const to: u32 = @intCast(timeout_ms);
    _ = setsockopt(t, SOL_SOCKET, SO_RCVTIMEO, &to, 4);
    var req_buf: [600]u8 = undefined;
    const req = std.fmt.bufPrint(&req_buf, "GET {s} HTTP/1.1\r\nHost: {d}.{d}.{d}.{d}:{d}\r\nAccept: text/xml, application/xml\r\nConnection: close\r\n\r\n", .{ u.path, u.ip[0], u.ip[1], u.ip[2], u.ip[3], u.port }) catch return null;
    if (send(t, req.ptr, @intCast(req.len), 0) != req.len) return null;
    var n: usize = 0;
    while (n < buf.len) {
        const got = recv(t, buf[n..].ptr, @intCast(buf.len - n), 0);
        if (got <= 0) break;
        n += @intCast(got);
    }
    return ssdp.httpBody(buf[0..n]);
}

/// 对本机每个 IPv4 网段逐个地址发一个 NetBIOS 节点状态查询，返回发了多少个。
/// 掩码比 /22 宽（地址太多）的网段只扫本机所在的 /24；回环和 169.254（没拿到地址）跳过。
fn netbiosSweep(s: SOCKET, trn_id: u16) usize {
    var q_buf: [50]u8 = undefined;
    const q = nbns.buildNodeStatus(&q_buf, trn_id);
    var tbl_buf: [16 * 1024]u8 align(4) = undefined;
    var size: u32 = tbl_buf.len;
    if (GetIpAddrTable(&tbl_buf, &size, 0) != 0) return 0;
    const count = std.mem.readInt(u32, tbl_buf[0..4], .little);
    const rows: [*]const MibIpAddrRow = @ptrCast(@alignCast(&tbl_buf[4]));
    var sent: usize = 0;
    for (rows[0..@min(count, (tbl_buf.len - 4) / @sizeOf(MibIpAddrRow))]) |row| {
        if (row.addr[0] == 127 or row.addr[0] == 0 or (row.addr[0] == 169 and row.addr[1] == 254)) continue;
        const ip = std.mem.readInt(u32, &row.addr, .big);
        var mask = std.mem.readInt(u32, &row.mask, .big);
        if (@popCount(mask) < 22) mask = 0xFFFFFF00;
        if (@popCount(mask) >= 31) continue;
        const net = ip & mask;
        const bcast = net | ~mask;
        var h = net + 1;
        while (h < bcast and sent < 4096) : (h += 1) {
            var addr: [4]u8 = undefined;
            std.mem.writeInt(u32, &addr, h, .big);
            const to: SockaddrIn = .{ .port = std.mem.nativeToBig(u16, nbns.port), .addr = addr };
            _ = sendto(s, q.ptr, @intCast(q.len), 0, &to, @sizeOf(SockaddrIn));
            sent += 1;
        }
    }
    return sent;
}

fn ipText(a: Allocator, ip: [4]u8) ![]u16 {
    var ipb: [16]u8 = undefined;
    const t = std.fmt.bufPrint(&ipb, "{d}.{d}.{d}.{d}", .{ ip[0], ip[1], ip[2], ip[3] }) catch unreachable;
    return std.unicode.utf8ToUtf16LeAlloc(a, t);
}

/// 设备给的文字不一定是合法 UTF-8；坏字节换成 U+FFFD。
fn utf16Lossy(a: Allocator, s: []const u8) ![]u16 {
    var out: std.ArrayList(u16) = .empty;
    var i: usize = 0;
    while (i < s.len) {
        const n = std.unicode.utf8ByteSequenceLength(s[i]) catch {
            try out.append(a, 0xFFFD);
            i += 1;
            continue;
        };
        if (i + n > s.len) {
            try out.append(a, 0xFFFD);
            break;
        }
        const cp = std.unicode.utf8Decode(s[i..][0..n]) catch {
            try out.append(a, 0xFFFD);
            i += 1;
            continue;
        };
        if (cp >= 0x10000) {
            const v = cp - 0x10000;
            try out.append(a, @intCast(0xD800 + (v >> 10)));
            try out.append(a, @intCast(0xDC00 + (v & 0x3FF)));
        } else try out.append(a, @intCast(cp));
        i += n;
    }
    return out.items;
}

fn eqlIgnoreCaseW(x: []const u16, y: []const u16) bool {
    if (x.len != y.len) return false;
    for (x, y) |p, q| {
        const lp = if (p >= 'a' and p <= 'z') p - 32 else p;
        const lq = if (q >= 'a' and q <= 'z') q - 32 else q;
        if (lp != lq) return false;
    }
    return true;
}

/// 本机的 IPv4 地址（gethostname + GetAddrInfoW）。
fn localIpv4(out: *[16][4]u8) usize {
    var hn: [256]u8 = undefined;
    if (gethostname(&hn, hn.len) != 0) return 0;
    const h8 = std.mem.sliceTo(&hn, 0);
    var hw: [256:0]u16 = undefined;
    const n = std.unicode.utf8ToUtf16Le(&hw, h8) catch return 0;
    hw[n] = 0;
    const hints: AddrInfoW = .{ .flags = 0, .family = AF_INET, .socktype = SOCK_DGRAM, .protocol = IPPROTO_UDP, .addrlen = 0, .canonname = null, .addr = null, .next = null };
    var res: ?*AddrInfoW = null;
    if (GetAddrInfoW(hw[0..n :0], null, &hints, &res) != 0) return 0;
    defer FreeAddrInfoW(res);
    var k: usize = 0;
    var it = res;
    while (it) |ai| : (it = ai.next) {
        const sa = ai.addr orelse continue;
        if (sa.family != AF_INET or k == out.len) continue;
        var dup = false;
        for (out[0..k]) |x| if (std.mem.eql(u8, &x, &sa.addr)) {
            dup = true;
        };
        if (!dup) {
            out[k] = sa.addr;
            k += 1;
        }
    }
    return k;
}

fn qpc() i64 {
    var t: i64 = 0;
    _ = std.os.windows.ntdll.RtlQueryPerformanceCounter(&t);
    return t;
}

fn msSince(t0: i64) f64 {
    var f: i64 = 1;
    _ = std.os.windows.ntdll.RtlQueryPerformanceFrequency(&f);
    return @as(f64, @floatFromInt(qpc() - t0)) * 1000 / @as(f64, @floatFromInt(f));
}

comptime {
    if (@sizeOf(usize) == 8) {
        std.debug.assert(@sizeOf(SockaddrIn) == 16);
        std.debug.assert(@offsetOf(AddrInfoW, "addr") == 32);
        std.debug.assert(@sizeOf(MibIpAddrRow) == 24);
        std.debug.assert(@offsetOf(FdSet, "array") == 8);
    }
}
