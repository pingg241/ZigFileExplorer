//! 找局域网里的计算机（导航窗格的“网络”）：自己发 WS-Discovery Probe（core/wsd.zig 拼报文、解析回复），
//! 每块网卡各往 239.255.255.250:3702 组播一次，收回单播的 ProbeMatches，留下 Types 里带 Computer 的；
//! 名字用 GetNameInfoW 从对方 IP 反查（DNS / LLMNR / NetBIOS 由系统决定），查不到就显示 IP。
//! 资源管理器的“网络”文件夹（Function Discovery）对比见基准第 28 节。
//!
//! 套接字 API 的声明按 Zig 自带 mingw-w64 的 winsock2.h / ws2tcpip.h，常量按 ws2ipdef.h / winsock2.h。

const std = @import("std");
const core = @import("core");
const wsd = core.wsd;
const win32 = @import("win32.zig");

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

extern "ws2_32" fn WSAStartup(u16, *[512]u8) callconv(.winapi) i32;
extern "ws2_32" fn socket(i32, i32, i32) callconv(.winapi) SOCKET;
extern "ws2_32" fn closesocket(SOCKET) callconv(.winapi) i32;
extern "ws2_32" fn setsockopt(SOCKET, i32, i32, *const anyopaque, i32) callconv(.winapi) i32;
extern "ws2_32" fn sendto(SOCKET, [*]const u8, i32, i32, *const SockaddrIn, i32) callconv(.winapi) i32;
extern "ws2_32" fn recvfrom(SOCKET, [*]u8, i32, i32, *SockaddrIn, *i32) callconv(.winapi) i32;
extern "ws2_32" fn gethostname([*]u8, i32) callconv(.winapi) i32;
extern "ws2_32" fn GetAddrInfoW(?[*:0]const u16, ?[*:0]const u16, ?*const AddrInfoW, *?*AddrInfoW) callconv(.winapi) i32;
extern "ws2_32" fn FreeAddrInfoW(?*AddrInfoW) callconv(.winapi) void;
extern "ws2_32" fn GetNameInfoW(*const SockaddrIn, i32, [*]u16, u32, ?[*]u16, u32, i32) callconv(.winapi) i32;

pub const Computer = struct {
    /// 显示名（反查到的主机名第一段，大写；查不到就是 IP）
    name: []u16,
    /// IP 文本
    ip: []u16,
    /// WS-Discovery 的终结点地址（去重用）
    endpoint: []u8,
};

pub const Result = struct {
    computers: std.ArrayList(Computer) = .empty,
    /// 收到的回复里不是计算机的设备（打印机等）
    other_devices: usize = 0,
    /// 发 Probe 用了几块网卡
    interfaces: usize = 0,
    /// 等回复花的时间、反查名字花的时间
    wait_ms: f64 = 0,
    names_ms: f64 = 0,
};

/// 发 Probe，等 `wait_ms` 毫秒收回复。字符串都在 `a` 里。
pub fn discover(a: Allocator, wait_ms: u32) !Result {
    var res: Result = .{};
    var wsa: [512]u8 align(8) = undefined;
    if (WSAStartup(0x0202, &wsa) != 0) return error.NetworkUnavailable;
    const s = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP);
    if (s == INVALID_SOCKET) return error.NetworkUnavailable;
    defer _ = closesocket(s);

    var ub: [36]u8 = undefined;
    var rnd: [16]u8 = undefined;
    // 只用来认出回给自己的回复，不需要密码学强度：计时器读数 + 进程号做种子
    var prng: std.Random.DefaultPrng = .init(@as(u64, @bitCast(qpc())) ^ (@as(u64, std.os.windows.GetCurrentProcessId()) << 32));
    prng.random().bytes(&rnd);
    const uuid = wsd.formatUuid(&ub, rnd);
    var pbuf: [1024]u8 = undefined;
    const probe = try wsd.buildProbe(&pbuf, uuid);
    const group: SockaddrIn = .{ .port = std.mem.nativeToBig(u16, wsd.port), .addr = wsd.ipv4_group };

    // 每块网卡各发一次（组播默认只走一块网卡）；拿不到本机地址就按默认路由发
    var ifs: [16][4]u8 = undefined;
    const n_if = localIpv4(&ifs);
    res.interfaces = @max(n_if, 1);
    for (0..2) |_| { // UDP 会丢包，和 nmap 一样发两遍
        if (n_if == 0) {
            _ = sendto(s, probe.ptr, @intCast(probe.len), 0, &group, @sizeOf(SockaddrIn));
        } else for (ifs[0..n_if]) |ip| {
            _ = setsockopt(s, IPPROTO_IP, IP_MULTICAST_IF, &ip, 4);
            _ = sendto(s, probe.ptr, @intCast(probe.len), 0, &group, @sizeOf(SockaddrIn));
        }
    }

    const t0 = qpc();
    var buf: [64 * 1024]u8 = undefined;
    var ips: std.ArrayList(SockaddrIn) = .empty;
    while (true) {
        const left = @as(f64, @floatFromInt(wait_ms)) - msSince(t0);
        if (left <= 1) break;
        const to: u32 = @intFromFloat(left);
        _ = setsockopt(s, SOL_SOCKET, SO_RCVTIMEO, &to, 4);
        var from: SockaddrIn = undefined;
        var flen: i32 = @sizeOf(SockaddrIn);
        const got = recvfrom(s, &buf, buf.len, 0, &from, &flen);
        if (got <= 0) continue; // 超时（下一轮 left 就不够了）或者收到截断的报文
        var reply = wsd.parseReply(buf[0..@intCast(got)], uuid) orelse continue;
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
            var ipb: [16]u8 = undefined;
            const ip_txt = std.fmt.bufPrint(&ipb, "{d}.{d}.{d}.{d}", .{ from.addr[0], from.addr[1], from.addr[2], from.addr[3] }) catch continue;
            try res.computers.append(a, .{
                .name = &.{},
                .ip = try std.unicode.utf8ToUtf16LeAlloc(a, ip_txt),
                .endpoint = try a.dupe(u8, m.endpoint),
            });
            try ips.append(a, from);
        }
    }
    res.wait_ms = msSince(t0);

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
    return res;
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
    }
}
