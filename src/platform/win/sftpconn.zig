//! SFTP 连接（Windows 这边）：TCP 套接字、随机数、主机密钥确认（known_hosts）、登录凭据，以及按主机复用的连接池。
//!
//! 协议本身在 core/ssh.zig、core/sftp.zig。这里：
//! - 套接字用 ws2_32（第一次用到才加载），随机数用 ProcessPrng（bcryptprimitives.dll，同样延迟加载）；
//! - 主机密钥先查用户的 `%USERPROFILE%\.ssh\known_hosts`（OpenSSH 的），再查 zfe 自己的 `%APPDATA%\zfe\known_hosts`；
//!   没见过的弹框给出指纹让用户确认（确认后记进 zfe 自己的文件），对不上的直接拒绝连接；
//! - 登录顺序和 OpenSSH 一样：ssh-agent（Windows 自带的 OpenSSH 代理，命名管道）里的钥匙、
//!   `~\.ssh\id_ed25519` / `id_ecdsa`（不加密的），再是密码（先找 Windows 凭据管理器里存过的，没有就弹系统的凭据框，可勾“记住”）。
//! 同一个 user@host:port 的连接复用；一个连接同一时间只给一个后台任务用（SRW 锁）。

const std = @import("std");
const core = @import("core");
const ssh = core.ssh;
const sftp = core.sftp;
const sshkey = core.sshkey;
const i18n = core.i18n;
const win32 = @import("win32.zig");
const lazydll = @import("lazydll.zig");
const windows = std.os.windows;

const L = std.unicode.utf8ToUtf16LeStringLiteral;

// ---------------------------------------------------------------- 套接字（winsock2.h / ws2def.h / ws2ipdef.h）

const SOCKET = usize;
const INVALID_SOCKET: SOCKET = std.math.maxInt(usize);
const AF_UNSPEC = 0;
const SOCK_STREAM = 1;
const IPPROTO_TCP = 6;
const TCP_NODELAY = 1;
const SOL_SOCKET = 0xffff;
const SO_RCVTIMEO = 0x1006;
const SO_SNDTIMEO = 0x1005;

const AddrInfoW = extern struct {
    flags: i32,
    family: i32,
    socktype: i32,
    protocol: i32,
    addrlen: usize,
    canonname: ?[*:0]u16,
    addr: ?*anyopaque,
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
fn connect(a0: SOCKET, a1: *const anyopaque, a2: i32) i32 {
    const f = lazydll.Proc("ws2_32.dll", "connect", *const fn (SOCKET, *const anyopaque, i32) callconv(.winapi) i32).get() orelse return -1;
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
fn GetAddrInfoW(a0: ?[*:0]const u16, a1: ?[*:0]const u16, a2: ?*const AddrInfoW, a3: *?*AddrInfoW) i32 {
    const f = lazydll.Proc("ws2_32.dll", "GetAddrInfoW", *const fn (?[*:0]const u16, ?[*:0]const u16, ?*const AddrInfoW, *?*AddrInfoW) callconv(.winapi) i32).get() orelse return -1;
    return f(a0, a1, a2, a3);
}
fn FreeAddrInfoW(a0: ?*AddrInfoW) void {
    const f = lazydll.Proc("ws2_32.dll", "FreeAddrInfoW", *const fn (?*AddrInfoW) callconv(.winapi) void).get() orelse return;
    f(a0);
}

fn sockRead(ctx: *anyopaque, buf: []u8) anyerror!usize {
    const s: *Session = @ptrCast(@alignCast(ctx));
    const n = recv(s.sock, buf.ptr, @intCast(@min(buf.len, 1 << 20)), 0);
    if (n <= 0) return error.ConnectionClosed;
    return @intCast(n);
}

fn sockWrite(ctx: *anyopaque, bytes: []const u8) anyerror!void {
    const s: *Session = @ptrCast(@alignCast(ctx));
    var rest = bytes;
    while (rest.len > 0) {
        const n = send(s.sock, rest.ptr, @intCast(@min(rest.len, 1 << 20)), 0);
        if (n <= 0) return error.ConnectionClosed;
        rest = rest[@intCast(n)..];
    }
}

fn dial(host: []const u8, port: u16) !SOCKET {
    var wsa: [512]u8 = undefined;
    if (WSAStartup(0x0202, &wsa) != 0) return error.NetworkUnavailable;
    var hw: [300]u16 = undefined;
    const hn = std.unicode.utf8ToUtf16Le(hw[0 .. hw.len - 1], host) catch return error.BadHost;
    hw[hn] = 0;
    var pw: [8]u16 = undefined;
    var pb: [8]u8 = undefined;
    const ps = std.fmt.bufPrint(&pb, "{d}", .{port}) catch unreachable;
    for (ps, 0..) |c, i| pw[i] = c;
    pw[ps.len] = 0;
    const hints: AddrInfoW = .{ .flags = 0, .family = AF_UNSPEC, .socktype = SOCK_STREAM, .protocol = IPPROTO_TCP, .addrlen = 0, .canonname = null, .addr = null, .next = null };
    var res: ?*AddrInfoW = null;
    if (GetAddrInfoW(hw[0..hn :0], pw[0..ps.len :0], &hints, &res) != 0) return error.HostNotFound;
    defer FreeAddrInfoW(res);
    var it = res;
    while (it) |ai| : (it = ai.next) {
        const s = socket(ai.family, ai.socktype, ai.protocol);
        if (s == INVALID_SOCKET) continue;
        if (connect(s, ai.addr.?, @intCast(ai.addrlen)) == 0) {
            const one: u32 = 1;
            _ = setsockopt(s, IPPROTO_TCP, TCP_NODELAY, &one, 4);
            // 服务器一分钟没回应就当断了（不会无限挂着后台任务）
            const to: u32 = 60_000;
            _ = setsockopt(s, SOL_SOCKET, SO_RCVTIMEO, &to, 4);
            _ = setsockopt(s, SOL_SOCKET, SO_SNDTIMEO, &to, 4);
            return s;
        }
        _ = closesocket(s);
    }
    return error.ConnectionRefused;
}

// ---------------------------------------------------------------- 随机数

fn random(buf: []u8) void {
    if (lazydll.Proc("bcryptprimitives.dll", "ProcessPrng", *const fn ([*]u8, usize) callconv(.winapi) win32.BOOL).get()) |f| {
        if (f(buf.ptr, buf.len).toBool()) return;
    }
    // 老系统：RtlGenRandom（advapi32 的 SystemFunction036）
    const g = lazydll.Proc("advapi32.dll", "SystemFunction036", *const fn ([*]u8, u32) callconv(.winapi) u8).get() orelse @panic("no system RNG");
    if (g(buf.ptr, @intCast(buf.len)) == 0) @panic("system RNG failed");
}

// ---------------------------------------------------------------- 文件小工具

extern "kernel32" fn GetEnvironmentVariableW([*:0]const u16, ?[*]u16, u32) callconv(.winapi) u32;

/// 环境变量拼上后缀，写成以 0 结尾的路径。
fn envPath(buf: []u16, comptime env: []const u8, comptime suffix: []const u8) ?[:0]const u16 {
    const n = GetEnvironmentVariableW(L(env), buf.ptr, @intCast(buf.len));
    if (n == 0 or n + suffix.len + 1 > buf.len) return null;
    const s = L(suffix);
    @memcpy(buf[n..][0..s.len], s);
    buf[n + s.len] = 0;
    return buf[0 .. n + s.len :0];
}

/// 读整个小文件（最多 `max` 字节）。
fn readSmall(gpa: std.mem.Allocator, path: [:0]const u16, max: usize) ?[]u8 {
    const h = win32.CreateFileW(path, win32.GENERIC_READ, win32.FILE_SHARE_ALL, null, win32.OPEN_EXISTING, 0, null);
    if (h == win32.INVALID_HANDLE_VALUE) return null;
    defer windows.CloseHandle(h);
    var size: i64 = 0;
    if (!win32.GetFileSizeEx(h, &size).toBool() or size < 0 or size > max) return null;
    const buf = gpa.alloc(u8, @intCast(size)) catch return null;
    var got: usize = 0;
    while (got < buf.len) {
        var n: u32 = 0;
        if (!win32.ReadFile(h, buf[got..].ptr, @intCast(buf.len - got), &n, null).toBool() or n == 0) break;
        got += n;
    }
    return buf[0..got];
}

const FILE_APPEND_DATA = 0x0004; // winnt.h
const OPEN_ALWAYS = 4; // fileapi.h

fn appendFile(path: [:0]const u16, bytes: []const u8) void {
    const h = win32.CreateFileW(path, FILE_APPEND_DATA, win32.FILE_SHARE_ALL, null, OPEN_ALWAYS, 0, null);
    if (h == win32.INVALID_HANDLE_VALUE) return;
    defer windows.CloseHandle(h);
    var n: u32 = 0;
    _ = win32.WriteFile(h, bytes.ptr, @intCast(bytes.len), &n, null);
}

// ---------------------------------------------------------------- 主机密钥

const HostCheck = struct {
    gpa: std.mem.Allocator,
    hwnd: ?win32.HWND,
    host: []const u8,
    port: u16,
    /// 确认框里用户点了“否”
    declined: bool = false,
    changed: bool = false,

    fn check(ctx: ?*anyopaque, key: []const u8) bool {
        const hc: *HostCheck = @ptrCast(@alignCast(ctx.?));
        var pb: [600]u16 = undefined;
        inline for (.{ .{ "USERPROFILE", "\\.ssh\\known_hosts" }, .{ "APPDATA", "\\zfe\\known_hosts" } }) |src| {
            if (envPath(&pb, src[0], src[1])) |p| if (readSmall(hc.gpa, p, 4 << 20)) |text| {
                defer hc.gpa.free(text);
                switch (sshkey.checkKnownHosts(text, hc.host, hc.port, key)) {
                    .known => return true,
                    .mismatch => {
                        hc.changed = true;
                        return false;
                    },
                    .unknown => {},
                }
            };
        }
        // 没见过：给指纹让用户确认（和 OpenSSH 第一次连的提示一样）
        var fb: [64]u8 = undefined;
        const fp = ssh.fingerprint(&fb, key);
        var mb: [1024]u8 = undefined;
        const msg = i18n.bufPrint(&mb, "第一次连接 {s}（端口 {d}）。\n\n服务器的 {s} 密钥指纹是：\n{s}\n\n确认这是你要连的服务器（可以问管理员核对指纹）再继续。以后连接时密钥变了会拒绝连接。\n\n继续连接吗？", .{ hc.host, hc.port, ssh.keyType(key), fp }) catch return false;
        var wb: [1100]u16 = undefined;
        const wn = std.unicode.utf8ToUtf16Le(wb[0 .. wb.len - 1], msg) catch return false;
        wb[wn] = 0;
        const r = win32.MessageBoxW(hc.hwnd, wb[0..wn :0], i18n.T("SFTP：确认服务器"), win32.MB_YESNO | win32.MB_ICONWARNING | win32.MB_DEFBUTTON2);
        if (r != win32.IDYES) {
            hc.declined = true;
            return false;
        }
        var db: [600]u16 = undefined;
        if (envPath(&db, "APPDATA", "\\zfe")) |d| _ = win32.CreateDirectoryW(d, null);
        if (envPath(&pb, "APPDATA", "\\zfe\\known_hosts")) |p| {
            var lb: [3000]u8 = undefined;
            if (sshkey.knownHostsLine(&lb, hc.host, hc.port, key)) |line| appendFile(p, line);
        }
        return true;
    }
};

// ---------------------------------------------------------------- 凭据（wincred.h）

const CRED_TYPE_GENERIC = 1;
const CRED_PERSIST_LOCAL_MACHINE = 2;
const CREDUI_FLAGS_INCORRECT_PASSWORD = 0x1;
const CREDUI_FLAGS_DO_NOT_PERSIST = 0x2;
const CREDUI_FLAGS_EXCLUDE_CERTIFICATES = 0x8;
const CREDUI_FLAGS_SHOW_SAVE_CHECK_BOX = 0x40;
const CREDUI_FLAGS_ALWAYS_SHOW_UI = 0x80;
const CREDUI_FLAGS_GENERIC_CREDENTIALS = 0x40000;
const CREDUI_FLAGS_KEEP_USERNAME = 0x100000;
const CREDUI_MAX_USERNAME_LENGTH = 256 + 1 + 256;
const CREDUI_MAX_PASSWORD_LENGTH = 512 / 2;
const ERROR_CANCELLED = 1223;

const CREDENTIALW = extern struct {
    Flags: u32 = 0,
    Type: u32 = CRED_TYPE_GENERIC,
    TargetName: ?[*:0]u16 = null,
    Comment: ?[*:0]u16 = null,
    LastWritten: u64 = 0,
    CredentialBlobSize: u32 = 0,
    CredentialBlob: ?[*]u8 = null,
    Persist: u32 = CRED_PERSIST_LOCAL_MACHINE,
    AttributeCount: u32 = 0,
    Attributes: ?*anyopaque = null,
    TargetAlias: ?[*:0]u16 = null,
    UserName: ?[*:0]u16 = null,
};

const CREDUI_INFOW = extern struct {
    cbSize: u32 = @sizeOf(CREDUI_INFOW),
    hwndParent: ?win32.HWND,
    pszMessageText: ?[*:0]const u16,
    pszCaptionText: ?[*:0]const u16,
    hbmBanner: ?*anyopaque = null,
};

extern "advapi32" fn CredReadW([*:0]const u16, u32, u32, *?*CREDENTIALW) callconv(.winapi) win32.BOOL;
extern "advapi32" fn CredWriteW(*const CREDENTIALW, u32) callconv(.winapi) win32.BOOL;
extern "advapi32" fn CredFree(?*anyopaque) callconv(.winapi) void;

fn credPrompt(info: *const CREDUI_INFOW, target: [*:0]const u16, err: u32, user: [*]u16, user_len: u32, pass: [*]u16, pass_len: u32, save: *win32.BOOL, flags: u32) u32 {
    const f = lazydll.Proc("credui.dll", "CredUIPromptForCredentialsW", *const fn (*const CREDUI_INFOW, [*:0]const u16, ?*anyopaque, u32, [*]u16, u32, [*]u16, u32, *win32.BOOL, u32) callconv(.winapi) u32).get() orelse return ERROR_CANCELLED;
    return f(info, target, null, err, user, user_len, pass, pass_len, save, flags);
}

/// Windows 凭据管理器里这个连接的目标名：zfe:sftp:user@host:port
fn targetName(buf: []u16, user: []const u8, host: []const u8, port: u16) ?[:0]const u16 {
    var b: [600]u8 = undefined;
    const s = std.fmt.bufPrint(&b, "zfe:sftp:{s}@{s}:{d}", .{ user, host, port }) catch return null;
    const n = std.unicode.utf8ToUtf16Le(buf[0 .. buf.len - 1], s) catch return null;
    buf[n] = 0;
    return buf[0..n :0];
}

// ---------------------------------------------------------------- 连接

pub const ConnectError = error{ Cancelled, HostKeyChanged, HostKeyDeclined, AuthFailed, HostNotFound, ConnectionRefused, NetworkUnavailable, BadHost };

pub const Session = struct {
    lock: win32.SRWLOCK = .{},
    gpa: std.mem.Allocator,
    user: []u8,
    host: []u8,
    port: u16,
    sock: SOCKET = INVALID_SOCKET,
    conn: ?*ssh.Conn = null,
    cl: ?sftp.Client = null,
    /// 登录后的主目录（sftp REALPATH "."）
    home: []u8 = &.{},
    /// 出过 I/O 错误：下次拿的时候重连
    dead: bool = true,

    fn teardown(s: *Session) void {
        if (s.cl) |*c| c.deinit();
        s.cl = null;
        if (s.conn) |c| {
            c.close();
            c.deinit();
        }
        s.conn = null;
        if (s.sock != INVALID_SOCKET) _ = closesocket(s.sock);
        s.sock = INVALID_SOCKET;
        s.gpa.free(s.home);
        s.home = &.{};
        s.dead = true;
    }

    pub fn client(s: *Session) *sftp.Client {
        return &s.cl.?;
    }

    /// 用完（`acquire` 拿到的）还回去。操作中出了连接层的错就先 `markDead`。
    pub fn release(s: *Session) void {
        win32.ReleaseSRWLockExclusive(&s.lock);
    }

    pub fn markDead(s: *Session) void {
        s.dead = true;
    }

    fn open(s: *Session, hwnd: ?win32.HWND) !void {
        s.teardown();
        s.sock = try dial(s.host, s.port);
        errdefer s.teardown();
        var hc: HostCheck = .{ .gpa = s.gpa, .hwnd = hwnd, .host = s.host, .port = s.port };
        const c = try ssh.Conn.init(s.gpa, .{ .ctx = s, .read = sockRead, .write = sockWrite }, random, .{ .ctx = &hc, .check = HostCheck.check });
        s.conn = c;
        c.handshake() catch |e| {
            if (hc.changed) return error.HostKeyChanged;
            if (hc.declined) return error.HostKeyDeclined;
            return e;
        };
        try c.requestUserauth();
        try s.login(hwnd);
        try c.openSubsystem("sftp");
        s.cl = try sftp.Client.init(s.gpa, c);
        s.home = try s.cl.?.realpath(".");
        s.dead = false;
    }

    fn login(s: *Session, hwnd: ?win32.HWND) !void {
        const c = s.conn.?;
        var mb: [256]u8 = undefined;
        const methods = (try c.authNone(s.user, &mb)) orelse return;
        var mcopy: [256]u8 = undefined;
        @memcpy(mcopy[0..methods.len], methods);
        const m = mcopy[0..methods.len];
        if (has(m, "publickey")) {
            if (try s.tryAgent()) return;
            if (try s.tryKeyFiles()) return;
        }
        if (has(m, "password") or has(m, "keyboard-interactive")) return s.tryPassword(hwnd, m);
        return error.AuthFailed;
    }

    fn has(list: []const u8, name: []const u8) bool {
        var it = std.mem.splitScalar(u8, list, ',');
        while (it.next()) |n| if (std.mem.eql(u8, n, name)) return true;
        return false;
    }

    // ---- ssh-agent（Windows 的 OpenSSH 代理服务：\\.\pipe\openssh-ssh-agent）

    const Agent = struct {
        h: windows.HANDLE,
        buf: [16 * 1024]u8 = undefined,

        fn transact(a: *Agent, req: []const u8) ?[]const u8 {
            var n: u32 = 0;
            if (!win32.WriteFile(a.h, req.ptr, @intCast(req.len), &n, null).toBool() or n != req.len) return null;
            var lb: [4]u8 = undefined;
            if (!readAll(a.h, &lb)) return null;
            const len = std.mem.readInt(u32, &lb, .big);
            if (len == 0 or len > a.buf.len) return null;
            if (!readAll(a.h, a.buf[0..len])) return null;
            return a.buf[0..len];
        }

        fn readAll(h: windows.HANDLE, out: []u8) bool {
            var got: usize = 0;
            while (got < out.len) {
                var n: u32 = 0;
                if (!win32.ReadFile(h, out[got..].ptr, @intCast(out.len - got), &n, null).toBool() or n == 0) return false;
                got += n;
            }
            return true;
        }

        fn sign(ctx: ?*anyopaque, data: []const u8, alg: []const u8, out: []u8) ?usize {
            const a: *Agent = @ptrCast(@alignCast(ctx.?));
            const blob = current_blob;
            var rb: [8 * 1024]u8 = undefined;
            const n = sshkey.agent.signRequest(&rb, blob, data, alg) orelse return null;
            const resp = a.transact(rb[0..n]) orelse return null;
            const sig = sshkey.agent.parseSignature(resp) orelse return null;
            if (sig.len > out.len) return null;
            @memcpy(out[0..sig.len], sig);
            return sig.len;
        }

        threadlocal var current_blob: []const u8 = &.{};
    };

    fn tryAgent(s: *Session) !bool {
        const h = win32.CreateFileW(L("\\\\.\\pipe\\openssh-ssh-agent"), win32.GENERIC_READ | win32.GENERIC_WRITE, 0, null, win32.OPEN_EXISTING, 0, null);
        if (h == win32.INVALID_HANDLE_VALUE) return false;
        defer windows.CloseHandle(h);
        const a = try s.gpa.create(Agent);
        defer s.gpa.destroy(a);
        a.* = .{ .h = h };
        const resp = a.transact(&sshkey.agent.list_request) orelse return false;
        // 钥匙先拷出来（transact 的缓冲区下一次会被覆盖）
        var keys: std.ArrayList([]u8) = .empty;
        defer {
            for (keys.items) |k| s.gpa.free(k);
            keys.deinit(s.gpa);
        }
        const Ctx = struct { gpa: std.mem.Allocator, keys: *std.ArrayList([]u8) };
        var ctx: Ctx = .{ .gpa = s.gpa, .keys = &keys };
        _ = sshkey.agent.parseIdentities(resp, &ctx, struct {
            fn f(c: *Ctx, blob: []const u8, _: []const u8) void {
                if (c.keys.items.len >= 8) return;
                const d = c.gpa.dupe(u8, blob) catch return;
                c.keys.append(c.gpa, d) catch c.gpa.free(d);
            }
        }.f);
        const c = s.conn.?;
        for (keys.items) |blob| {
            const kt = ssh.keyType(blob);
            const alg = if (std.mem.eql(u8, kt, "ssh-rsa")) c.rsaSigAlg() else kt;
            if (!std.mem.eql(u8, kt, "ssh-rsa") and !std.mem.eql(u8, kt, "ssh-ed25519") and !std.mem.eql(u8, kt, "ecdsa-sha2-nistp256") and
                !std.mem.eql(u8, kt, "ecdsa-sha2-nistp384") and !std.mem.eql(u8, kt, "ecdsa-sha2-nistp521")) continue;
            if (!try c.authPublicKeyOk(s.user, alg, blob)) continue;
            Agent.current_blob = blob;
            if (try c.authPublicKey(s.user, .{ .ctx = a, .pub_blob = blob, .alg = alg, .sign = Agent.sign })) return true;
        }
        return false;
    }

    fn tryKeyFiles(s: *Session) !bool {
        const c = s.conn.?;
        inline for (.{ "\\.ssh\\id_ed25519", "\\.ssh\\id_ecdsa" }) |suffix| {
            var pb: [600]u16 = undefined;
            if (envPath(&pb, "USERPROFILE", suffix)) |p| if (readSmall(s.gpa, p, 64 * 1024)) |text| {
                defer {
                    std.crypto.secureZero(u8, text);
                    s.gpa.free(text);
                }
                // 加了密码的钥匙这里不问密码（交给 ssh-agent：ssh-add 一次就行）
                if (sshkey.parsePrivate(text, null)) |key_v| {
                    var key = key_v;
                    defer key.wipe();
                    if (try c.authPublicKeyOk(s.user, key.alg(), key.public())) {
                        const signer: ssh.Conn.Signer = .{ .ctx = &key, .pub_blob = key.public(), .alg = key.alg(), .sign = struct {
                            fn f(ctx: ?*anyopaque, d: []const u8, _: []const u8, out: []u8) ?usize {
                                const k: *sshkey.Key = @ptrCast(@alignCast(ctx.?));
                                return k.sign(d, out);
                            }
                        }.f };
                        if (try c.authPublicKey(s.user, signer)) return true;
                    }
                } else |_| {}
            };
        }
        return false;
    }

    fn tryPassword(s: *Session, hwnd: ?win32.HWND, methods: []const u8) !void {
        const c = s.conn.?;
        var tb: [600]u16 = undefined;
        const target = targetName(&tb, s.user, s.host, s.port) orelse return error.AuthFailed;
        var pass8: [CREDUI_MAX_PASSWORD_LENGTH * 3]u8 = undefined;
        defer std.crypto.secureZero(u8, &pass8);
        // 凭据管理器里存过的
        var cred: ?*CREDENTIALW = null;
        if (CredReadW(target, CRED_TYPE_GENERIC, 0, &cred).toBool()) {
            defer CredFree(cred);
            const cr = cred.?;
            if (cr.CredentialBlob) |blob| if (cr.CredentialBlobSize <= pass8.len) {
                const p = blob[0..cr.CredentialBlobSize];
                if (try s.passwordAttempt(c, methods, p)) return;
            };
        }
        var failed = false;
        var tries: usize = 0;
        while (tries < 3) : (tries += 1) {
            var user_w: [CREDUI_MAX_USERNAME_LENGTH + 1]u16 = @splat(0);
            const un = std.unicode.utf8ToUtf16Le(user_w[0..CREDUI_MAX_USERNAME_LENGTH], s.user) catch return error.AuthFailed;
            _ = un;
            var pass_w: [CREDUI_MAX_PASSWORD_LENGTH + 1]u16 = @splat(0);
            defer std.crypto.secureZero(u16, &pass_w);
            var save: win32.BOOL = .FALSE;
            var cap: [300]u8 = undefined;
            const caption8 = i18n.bufPrint(&cap, "登录到 {s}", .{s.host}) catch "SFTP";
            var capw: [300]u16 = undefined;
            const cn = std.unicode.utf8ToUtf16Le(capw[0 .. capw.len - 1], caption8) catch 0;
            capw[cn] = 0;
            const info: CREDUI_INFOW = .{ .hwndParent = hwnd, .pszMessageText = i18n.T("输入这台 SFTP 服务器上的用户名和密码"), .pszCaptionText = capw[0..cn :0] };
            const flags: u32 = CREDUI_FLAGS_GENERIC_CREDENTIALS | CREDUI_FLAGS_ALWAYS_SHOW_UI | CREDUI_FLAGS_DO_NOT_PERSIST |
                CREDUI_FLAGS_SHOW_SAVE_CHECK_BOX | CREDUI_FLAGS_EXCLUDE_CERTIFICATES | CREDUI_FLAGS_KEEP_USERNAME |
                (if (failed) @as(u32, CREDUI_FLAGS_INCORRECT_PASSWORD) else 0);
            const r = credPrompt(&info, target, 0, &user_w, user_w.len - 1, &pass_w, pass_w.len - 1, &save, flags);
            if (r != 0) return error.Cancelled;
            const pl = std.mem.indexOfScalar(u16, &pass_w, 0) orelse pass_w.len;
            const p8n = std.unicode.utf16LeToUtf8(&pass8, pass_w[0..pl]) catch return error.AuthFailed;
            if (try s.passwordAttempt(c, methods, pass8[0..p8n])) {
                if (save.toBool()) {
                    var t2: [600]u16 = undefined;
                    @memcpy(t2[0..target.len], target);
                    t2[target.len] = 0;
                    const cr: CREDENTIALW = .{
                        .TargetName = t2[0..target.len :0],
                        .CredentialBlobSize = @intCast(p8n),
                        .CredentialBlob = &pass8,
                        .UserName = user_w[0..std.mem.indexOfScalar(u16, &user_w, 0).? :0],
                    };
                    _ = CredWriteW(&cr, 0);
                }
                return;
            }
            failed = true;
        }
        return error.AuthFailed;
    }

    fn passwordAttempt(s: *Session, c: *ssh.Conn, methods: []const u8, p: []const u8) !bool {
        if (has(methods, "password")) return c.authPassword(s.user, p);
        return c.authKeyboard(s.user, p);
    }
};

var pool_lock: win32.SRWLOCK = .{};
var pool: std.ArrayList(*Session) = .empty;

/// 拿到 user@host:port 的连接（独占，用完 `release`）；没有或断了就连（可能弹确认框、凭据框）。
/// 在后台线程里调。`user` 为空时用 Windows 的用户名（和 OpenSSH 一样）。
pub fn acquire(gpa: std.mem.Allocator, user_in: []const u8, host: []const u8, port: u16, hwnd: ?win32.HWND) !*Session {
    var ub: [256]u8 = undefined;
    var user = user_in;
    if (user.len == 0) {
        var wb: [257]u16 = undefined;
        const n = GetEnvironmentVariableW(L("USERNAME"), &wb, wb.len);
        if (n > 0 and n < wb.len) {
            const k = std.unicode.utf16LeToUtf8(&ub, wb[0..n]) catch 0;
            user = ub[0..k];
        }
    }
    const s = blk: {
        win32.AcquireSRWLockExclusive(&pool_lock);
        defer win32.ReleaseSRWLockExclusive(&pool_lock);
        for (pool.items) |p| {
            if (p.port == port and std.mem.eql(u8, p.user, user) and std.ascii.eqlIgnoreCase(p.host, host)) break :blk p;
        }
        // 连接池里的会话一直留到程序退出（数量很少）
        const p = try std.heap.page_allocator.create(Session);
        errdefer std.heap.page_allocator.destroy(p);
        const pa = std.heap.page_allocator;
        p.* = .{ .gpa = pa, .user = try pa.dupe(u8, user), .host = try pa.dupe(u8, host), .port = port };
        try pool.append(pa, p);
        break :blk p;
    };
    _ = gpa;
    win32.AcquireSRWLockExclusive(&s.lock);
    if (s.dead) s.open(hwnd) catch |e| {
        s.teardown();
        win32.ReleaseSRWLockExclusive(&s.lock);
        return e;
    };
    return s;
}

/// 关掉所有连接（程序退出时）。
pub fn closeAll() void {
    win32.AcquireSRWLockExclusive(&pool_lock);
    defer win32.ReleaseSRWLockExclusive(&pool_lock);
    for (pool.items) |s| {
        win32.AcquireSRWLockExclusive(&s.lock);
        s.teardown();
        win32.ReleaseSRWLockExclusive(&s.lock);
    }
}
