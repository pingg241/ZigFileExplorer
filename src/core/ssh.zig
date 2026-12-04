//! SSH 客户端（RFC 4251–4254），只做 SFTP 要的那部分：
//! - 密钥交换：curve25519-sha256（RFC 8731），带 OpenSSH 的严格密钥交换（kex-strict，防 Terrapin 攻击）
//! - 服务器身份：ssh-ed25519、ecdsa-sha2-nistp256、rsa-sha2-512 / rsa-sha2-256
//! - 加密：chacha20-poly1305@openssh.com（OpenSSH 默认）；aes256-ctr / aes128-ctr + hmac-sha2-256(-etm)（其他服务器）
//! - 登录：公钥（自己签，或者交给 ssh-agent 签）、密码、键盘交互（只有一个提示时当密码填）
//! - 一个 session 通道，跑 sftp 子系统
//!
//! 全部用 Zig 标准库的密码学实现，不依赖系统的 SSH。收发字节交给调用方（`Io`），随机数也是（`Random`），
//! 所以这里是纯逻辑，能在 Linux 上对着真的 SSH 服务器做测试。服务器的主机密钥对不对由调用方判断（`HostKeyCheck`）。

const std = @import("std");
const crypto = std.crypto;
const Sha256 = crypto.hash.sha2.Sha256;
const Sha512 = crypto.hash.sha2.Sha512;
const X25519 = crypto.dh.X25519;
const Ed25519 = crypto.sign.Ed25519;
const ChaCha = crypto.stream.chacha.ChaCha20With64BitNonce;
const Poly1305 = crypto.onetimeauth.Poly1305;
const HmacSha256 = crypto.auth.hmac.sha2.HmacSha256;
const Aes128 = crypto.core.aes.Aes128;
const Aes256 = crypto.core.aes.Aes256;

pub const Error = error{
    ConnectionClosed,
    ProtocolError,
    BadVersion,
    NoCommonAlgorithm,
    HostKeyRejected,
    BadHostKeySignature,
    MacMismatch,
    PacketTooLarge,
    AuthFailed,
    ChannelOpenFailed,
    SubsystemFailed,
    Disconnected,
    OutOfMemory,
};

/// 收发字节。`read` 读到对方关连接返回 0。
pub const Io = struct {
    ctx: *anyopaque,
    read: *const fn (ctx: *anyopaque, buf: []u8) anyerror!usize,
    write: *const fn (ctx: *anyopaque, bytes: []const u8) anyerror!void,
};

/// 填密码学强度的随机字节。
pub const Random = *const fn (buf: []u8) void;

/// 服务器的主机密钥（K_S，SSH 线格式）。返回 false 就断开（不认识或对不上）。
pub const HostKeyCheck = struct {
    ctx: ?*anyopaque = null,
    check: *const fn (ctx: ?*anyopaque, key_blob: []const u8) bool,
};

const Msg = struct {
    const disconnect = 1;
    const ignore = 2;
    const unimplemented = 3;
    const debug = 4;
    const service_request = 5;
    const service_accept = 6;
    const ext_info = 7;
    const kexinit = 20;
    const newkeys = 21;
    const kex_ecdh_init = 30;
    const kex_ecdh_reply = 31;
    const userauth_request = 50;
    const userauth_failure = 51;
    const userauth_success = 52;
    const userauth_banner = 53;
    const userauth_60 = 60; // PK_OK / INFO_REQUEST / PASSWD_CHANGEREQ，看用的方法
    const userauth_info_response = 61;
    const global_request = 80;
    const request_failure = 82;
    const channel_open = 90;
    const channel_open_confirmation = 91;
    const channel_open_failure = 92;
    const channel_window_adjust = 93;
    const channel_data = 94;
    const channel_extended_data = 95;
    const channel_eof = 96;
    const channel_close = 97;
    const channel_request = 98;
    const channel_success = 99;
    const channel_failure = 100;
};

pub const client_version = "SSH-2.0-zfe_1.0";

const kex_algs = "curve25519-sha256,curve25519-sha256@libssh.org,ext-info-c,kex-strict-c-v00@openssh.com";
const hostkey_algs = "ssh-ed25519,ecdsa-sha2-nistp256,rsa-sha2-512,rsa-sha2-256";
const cipher_algs = "chacha20-poly1305@openssh.com,aes256-ctr,aes128-ctr";
const mac_algs = "hmac-sha2-256-etm@openssh.com,hmac-sha2-256";

// ---------------------------------------------------------------- 编码

/// 往固定缓冲区里写 SSH 的基本类型。
pub const W = struct {
    b: []u8,
    n: usize = 0,

    pub fn byte(w: *W, v: u8) void {
        w.b[w.n] = v;
        w.n += 1;
    }
    pub fn u32be(w: *W, v: u32) void {
        std.mem.writeInt(u32, w.b[w.n..][0..4], v, .big);
        w.n += 4;
    }
    pub fn u64be(w: *W, v: u64) void {
        std.mem.writeInt(u64, w.b[w.n..][0..8], v, .big);
        w.n += 8;
    }
    pub fn raw(w: *W, s: []const u8) void {
        @memcpy(w.b[w.n..][0..s.len], s);
        w.n += s.len;
    }
    pub fn str(w: *W, s: []const u8) void {
        w.u32be(@intCast(s.len));
        w.raw(s);
    }
    pub fn boolean(w: *W, v: bool) void {
        w.byte(@intFromBool(v));
    }
    /// 无符号大端整数按 mpint 写（去掉前导 0，最高位是 1 时补一个 0）。
    pub fn mpint(w: *W, be: []const u8) void {
        var s = be;
        while (s.len > 0 and s[0] == 0) s = s[1..];
        const pad = s.len > 0 and s[0] & 0x80 != 0;
        w.u32be(@intCast(s.len + @intFromBool(pad)));
        if (pad) w.byte(0);
        w.raw(s);
    }
    pub fn slice(w: *const W) []u8 {
        return w.b[0..w.n];
    }
};

/// 读 SSH 的基本类型；越界返回 ProtocolError。
pub const R = struct {
    b: []const u8,
    i: usize = 0,

    pub fn byte(r: *R) Error!u8 {
        if (r.i >= r.b.len) return error.ProtocolError;
        r.i += 1;
        return r.b[r.i - 1];
    }
    pub fn u32be(r: *R) Error!u32 {
        if (r.b.len - r.i < 4) return error.ProtocolError;
        r.i += 4;
        return std.mem.readInt(u32, r.b[r.i - 4 ..][0..4], .big);
    }
    pub fn u64be(r: *R) Error!u64 {
        if (r.b.len - r.i < 8) return error.ProtocolError;
        r.i += 8;
        return std.mem.readInt(u64, r.b[r.i - 8 ..][0..8], .big);
    }
    pub fn take(r: *R, n: usize) Error![]const u8 {
        if (r.b.len - r.i < n) return error.ProtocolError;
        r.i += n;
        return r.b[r.i - n .. r.i];
    }
    pub fn str(r: *R) Error![]const u8 {
        const n = try r.u32be();
        return r.take(n);
    }
    pub fn boolean(r: *R) Error!bool {
        return (try r.byte()) != 0;
    }
    pub fn rest(r: *R) []const u8 {
        return r.b[r.i..];
    }
};

/// 逗号分隔的名字列表里有没有 `name`。
fn listHas(list: []const u8, name: []const u8) bool {
    var it = std.mem.splitScalar(u8, list, ',');
    while (it.next()) |n| if (std.mem.eql(u8, n, name)) return true;
    return false;
}

/// 按客户端的优先顺序挑第一个服务器也支持的（RFC 4253 7.1）。
fn negotiate(ours: []const u8, theirs: []const u8) ?[]const u8 {
    var it = std.mem.splitScalar(u8, ours, ',');
    while (it.next()) |n| if (listHas(theirs, n)) return n;
    return null;
}

// ---------------------------------------------------------------- 加密

const Cipher = enum { none, chacha, aes128, aes256 };

const AesCtx = union(enum) {
    a128: crypto.core.aes.AesEncryptCtx(Aes128),
    a256: crypto.core.aes.AesEncryptCtx(Aes256),
};

/// 一个方向的加密状态。
const Dir = struct {
    cipher: Cipher = .none,
    seq: u32 = 0,
    // chacha20-poly1305@openssh.com：前 32 字节加密内容，后 32 字节加密长度
    k_main: [32]u8 = undefined,
    k_len: [32]u8 = undefined,
    // aes-ctr + hmac
    aes: AesCtx = undefined,
    ctr: [16]u8 = undefined,
    mac_key: [32]u8 = undefined,
    etm: bool = false,

    fn blockSize(d: *const Dir) usize {
        return switch (d.cipher) {
            .none, .chacha => 8,
            .aes128, .aes256 => 16,
        };
    }

    fn macLen(d: *const Dir) usize {
        return switch (d.cipher) {
            .none => 0,
            .chacha => 16,
            .aes128, .aes256 => 32,
        };
    }

    /// 长度字段在不在加密之外（etm 和 chacha 都是长度单独处理，对齐时不算它）。
    fn lenOutside(d: *const Dir) bool {
        return d.cipher == .chacha or (d.cipher != .none and d.etm);
    }

    /// AES-CTR 原地加解密（长度是 16 的倍数），计数器往后走。
    fn ctrXor(d: *Dir, buf: []u8) void {
        switch (d.aes) {
            inline else => |ctx| crypto.core.modes.ctr(@TypeOf(ctx), ctx, buf, buf, d.ctr, .big),
        }
        var c = std.mem.readInt(u128, &d.ctr, .big);
        c +%= @intCast(buf.len / 16);
        std.mem.writeInt(u128, &d.ctr, c, .big);
    }

    fn chachaNonce(d: *const Dir) [8]u8 {
        var n: [8]u8 = undefined;
        std.mem.writeInt(u64, &n, d.seq, .big);
        return n;
    }

    fn hmac(d: *const Dir, out: *[32]u8, parts: []const []const u8) void {
        var h = HmacSha256.init(&d.mac_key);
        var sb: [4]u8 = undefined;
        std.mem.writeInt(u32, &sb, d.seq, .big);
        h.update(&sb);
        for (parts) |p| h.update(p);
        h.final(out);
    }
};

// ---------------------------------------------------------------- 连接

pub const max_packet = 256 * 1024;
const recv_window: u32 = 4 * 1024 * 1024;
const recv_max_packet: u32 = 32768;

pub const Conn = struct {
    gpa: std.mem.Allocator,
    io: Io,
    random: Random,

    rbuf: []u8,
    rlen: usize = 0,
    /// 读出来的明文包（payload）在 rbuf 里的位置；下一次 readPacket 前有效
    sbuf: []u8,

    in: Dir = .{},
    out: Dir = .{},
    session_id: [32]u8 = undefined,
    have_session: bool = false,
    strict: bool = false,
    server_version: [256]u8 = undefined,
    server_version_len: usize = 0,
    /// 服务器的 server-sig-algs（EXT_INFO），用 RSA 密钥登录时选签名算法
    server_sig_algs: [512]u8 = undefined,
    server_sig_algs_len: usize = 0,
    host_key_check: HostKeyCheck,
    /// 服务器主机密钥（K_S）
    host_key: [2048]u8 = undefined,
    host_key_len: usize = 0,

    // 通道
    chan_local: u32 = 0,
    chan_remote: u32 = 0,
    remote_window: u64 = 0,
    remote_max_packet: u32 = 0,
    local_window: u32 = recv_window,
    chan_open: bool = false,
    chan_eof: bool = false,
    /// 通道收到的数据里还没交给调用方的
    data: std.ArrayList(u8) = .empty,
    data_off: usize = 0,

    pub fn init(gpa: std.mem.Allocator, io: Io, random: Random, check: HostKeyCheck) Error!*Conn {
        const c = try gpa.create(Conn);
        errdefer gpa.destroy(c);
        const rbuf = try gpa.alloc(u8, max_packet + 64);
        errdefer gpa.free(rbuf);
        const sbuf = try gpa.alloc(u8, max_packet + 64);
        c.* = .{ .gpa = gpa, .io = io, .random = random, .rbuf = rbuf, .sbuf = sbuf, .host_key_check = check };
        return c;
    }

    pub fn deinit(c: *Conn) void {
        const gpa = c.gpa;
        crypto.secureZero(u8, std.mem.asBytes(&c.in));
        crypto.secureZero(u8, std.mem.asBytes(&c.out));
        gpa.free(c.rbuf);
        gpa.free(c.sbuf);
        c.data.deinit(gpa);
        gpa.destroy(c);
    }

    pub fn serverVersion(c: *const Conn) []const u8 {
        return c.server_version[0..c.server_version_len];
    }

    pub fn hostKey(c: *const Conn) []const u8 {
        return c.host_key[0..c.host_key_len];
    }

    // ---- 底层读

    fn fill(c: *Conn, n: usize) Error!void {
        if (n > c.rbuf.len) return error.PacketTooLarge;
        while (c.rlen < n) {
            const k = c.io.read(c.io.ctx, c.rbuf[c.rlen..]) catch return error.ConnectionClosed;
            if (k == 0) return error.ConnectionClosed;
            c.rlen += k;
        }
    }

    fn consume(c: *Conn, n: usize) void {
        std.mem.copyForwards(u8, c.rbuf[0 .. c.rlen - n], c.rbuf[n..c.rlen]);
        c.rlen -= n;
    }

    fn send(c: *Conn, bytes: []const u8) Error!void {
        c.io.write(c.io.ctx, bytes) catch return error.ConnectionClosed;
    }

    // ---- 版本交换（RFC 4253 4.2）

    fn exchangeVersions(c: *Conn) Error!void {
        try c.send(client_version ++ "\r\n");
        // 服务器在版本行前面可以先发几行别的
        var lines: usize = 0;
        while (lines < 64) : (lines += 1) {
            var end: usize = 0;
            while (true) {
                if (std.mem.indexOfScalar(u8, c.rbuf[0..c.rlen], '\n')) |i| {
                    end = i;
                    break;
                }
                if (c.rlen >= 1024) return error.BadVersion;
                const k = c.io.read(c.io.ctx, c.rbuf[c.rlen..1024]) catch return error.ConnectionClosed;
                if (k == 0) return error.ConnectionClosed;
                c.rlen += k;
            }
            var line = c.rbuf[0..end];
            if (line.len > 0 and line[line.len - 1] == '\r') line = line[0 .. line.len - 1];
            if (std.mem.startsWith(u8, line, "SSH-")) {
                if (!std.mem.startsWith(u8, line, "SSH-2.0-") and !std.mem.startsWith(u8, line, "SSH-1.99-")) return error.BadVersion;
                if (line.len > c.server_version.len) return error.BadVersion;
                @memcpy(c.server_version[0..line.len], line);
                c.server_version_len = line.len;
                c.consume(end + 1);
                return;
            }
            c.consume(end + 1);
        }
        return error.BadVersion;
    }

    // ---- 包

    /// 发一个包（payload 已经在 `payload` 里）。
    pub fn writePacket(c: *Conn, payload: []const u8) Error!void {
        const d = &c.out;
        const bs = d.blockSize();
        const outside: usize = if (d.lenOutside()) 4 else 0;
        // 对齐的部分：（长度字段，除非在外面）+ 1 + payload + padding
        var pad = bs - ((4 - outside + 1 + payload.len) % bs);
        if (pad < 4) pad += bs;
        const plen = 1 + payload.len + pad;
        const total = 4 + plen + d.macLen();
        if (total > c.sbuf.len) return error.PacketTooLarge;
        const p = c.sbuf[0..total];
        std.mem.writeInt(u32, p[0..4], @intCast(plen), .big);
        p[4] = @intCast(pad);
        @memcpy(p[5..][0..payload.len], payload);
        c.random(p[5 + payload.len ..][0..pad]);
        const body = p[0 .. 4 + plen];
        switch (d.cipher) {
            .none => {},
            .chacha => {
                const nonce = d.chachaNonce();
                ChaCha.xor(body[0..4], body[0..4], 0, d.k_len, nonce);
                ChaCha.xor(body[4..], body[4..], 1, d.k_main, nonce);
                var pk: [64]u8 = @splat(0);
                ChaCha.xor(&pk, &pk, 0, d.k_main, nonce);
                Poly1305.create(p[body.len..][0..16], body, pk[0..32]);
            },
            .aes128, .aes256 => {
                if (d.etm) {
                    d.ctrXor(body[4..]);
                    d.hmac(p[body.len..][0..32], &.{body});
                } else {
                    d.hmac(p[body.len..][0..32], &.{body});
                    d.ctrXor(body);
                }
            },
        }
        d.seq +%= 1;
        try c.send(p);
    }

    /// 读一个包，返回 payload（下一次读之前有效）。不处理任何消息。
    fn readRaw(c: *Conn) Error![]u8 {
        const d = &c.in;
        const bs = d.blockSize();
        const ml = d.macLen();
        var plen: usize = 0;
        switch (d.cipher) {
            .none => {
                try c.fill(4);
                plen = std.mem.readInt(u32, c.rbuf[0..4], .big);
            },
            .chacha => {
                try c.fill(4);
                var lb: [4]u8 = c.rbuf[0..4].*;
                ChaCha.xor(&lb, &lb, 0, d.k_len, d.chachaNonce());
                plen = std.mem.readInt(u32, &lb, .big);
            },
            .aes128, .aes256 => {
                if (d.etm) {
                    try c.fill(4);
                    plen = std.mem.readInt(u32, c.rbuf[0..4], .big);
                } else {
                    // 先解第一块拿长度；这块解完放回去，后面整包一起处理
                    try c.fill(16);
                    d.ctrXor(c.rbuf[0..16]);
                    plen = std.mem.readInt(u32, c.rbuf[0..4], .big);
                }
            },
        }
        if (plen < 5 or plen > max_packet) return error.PacketTooLarge;
        const aligned = if (d.lenOutside()) plen else 4 + plen;
        if (aligned % bs != 0) return error.ProtocolError;
        const total = 4 + plen + ml;
        try c.fill(total);
        const body = c.rbuf[0 .. 4 + plen];
        switch (d.cipher) {
            .none => {},
            .chacha => {
                const nonce = d.chachaNonce();
                var pk: [64]u8 = @splat(0);
                ChaCha.xor(&pk, &pk, 0, d.k_main, nonce);
                var tag: [16]u8 = undefined;
                Poly1305.create(&tag, body, pk[0..32]);
                if (!crypto.timing_safe.eql([16]u8, tag, c.rbuf[body.len..][0..16].*)) return error.MacMismatch;
                ChaCha.xor(body[4..], body[4..], 1, d.k_main, nonce);
                std.mem.writeInt(u32, body[0..4], @intCast(plen), .big);
            },
            .aes128, .aes256 => {
                var tag: [32]u8 = undefined;
                if (d.etm) {
                    d.hmac(&tag, &.{body});
                    if (!crypto.timing_safe.eql([32]u8, tag, c.rbuf[body.len..][0..32].*)) return error.MacMismatch;
                    d.ctrXor(body[4..]);
                } else {
                    d.ctrXor(body[16..]);
                    d.hmac(&tag, &.{body});
                    if (!crypto.timing_safe.eql([32]u8, tag, c.rbuf[body.len..][0..32].*)) return error.MacMismatch;
                }
            },
        }
        d.seq +%= 1;
        const pad = body[4];
        if (@as(usize, pad) + 1 > plen) return error.ProtocolError;
        const payload_len = plen - 1 - pad;
        // 拷到 sbuf 的后半，好把 rbuf 里这一包让出来（下一包可能已经读进来了）
        const out = c.sbuf[c.sbuf.len - payload_len ..];
        @memcpy(out, body[5..][0..payload_len]);
        c.consume(total);
        if (payload_len == 0) return error.ProtocolError;
        return out;
    }

    /// 读一个包，顺手处理连接层的杂事（忽略、调试、全局请求、重新密钥交换、通道数据）。
    /// 通道数据放进 `c.data`，窗口调整记下来；返回调用方要处理的那个包。
    fn readPacket(c: *Conn) Error![]u8 {
        while (true) {
            const p = try c.readRaw();
            switch (p[0]) {
                Msg.ignore, Msg.debug, Msg.unimplemented => {
                    if (c.strict and !c.have_session) return error.ProtocolError;
                    continue;
                },
                Msg.disconnect => return error.Disconnected,
                Msg.ext_info => {
                    c.readExtInfo(p);
                    continue;
                },
                Msg.kexinit => {
                    if (!c.have_session) return p;
                    // 服务器发起重新交换密钥（按数据量或时间），会话 ID 不变
                    try c.kex(p);
                    continue;
                },
                Msg.global_request => {
                    var r: R = .{ .b = p[1..] };
                    _ = try r.str();
                    if (try r.boolean()) try c.writePacket(&.{Msg.request_failure});
                    continue;
                },
                else => return p,
            }
        }
    }

    fn readExtInfo(c: *Conn, p: []const u8) void {
        var r: R = .{ .b = p[1..] };
        const n = r.u32be() catch return;
        for (0..n) |_| {
            const name = r.str() catch return;
            const v = r.str() catch return;
            if (std.mem.eql(u8, name, "server-sig-algs") and v.len <= c.server_sig_algs.len) {
                @memcpy(c.server_sig_algs[0..v.len], v);
                c.server_sig_algs_len = v.len;
            }
        }
    }

    // ---- 密钥交换

    /// 连上：版本交换 + 第一次密钥交换。
    pub fn handshake(c: *Conn) Error!void {
        try c.exchangeVersions();
        const p = try c.readPacket();
        if (p[0] != Msg.kexinit) return error.ProtocolError;
        try c.kex(p);
    }

    fn kex(c: *Conn, server_kexinit_pkt: []const u8) Error!void {
        // 服务器的 KEXINIT 存一份（readPacket 的缓冲区下次会被覆盖）
        const i_s = try c.gpa.dupe(u8, server_kexinit_pkt);
        defer c.gpa.free(i_s);

        var kb: [1024]u8 = undefined;
        var w: W = .{ .b = &kb };
        w.byte(Msg.kexinit);
        var cookie: [16]u8 = undefined;
        c.random(&cookie);
        w.raw(&cookie);
        w.str(if (c.have_session) "curve25519-sha256,curve25519-sha256@libssh.org" else kex_algs);
        w.str(hostkey_algs);
        w.str(cipher_algs);
        w.str(cipher_algs);
        w.str(mac_algs);
        w.str(mac_algs);
        w.str("none");
        w.str("none");
        w.str("");
        w.str("");
        w.boolean(false);
        w.u32be(0);
        const i_c = w.slice();
        try c.writePacket(i_c);

        // 解析服务器的算法列表
        var r: R = .{ .b = i_s[1..] };
        _ = try r.take(16);
        const s_kex = try r.str();
        const s_hostkey = try r.str();
        const s_enc_cs = try r.str();
        const s_enc_sc = try r.str();
        const s_mac_cs = try r.str();
        const s_mac_sc = try r.str();
        const s_comp_cs = try r.str();
        const s_comp_sc = try r.str();
        _ = try r.str();
        _ = try r.str();
        const first_follows = try r.boolean();
        if (!c.have_session and listHas(s_kex, "kex-strict-s-v00@openssh.com")) c.strict = true;
        // 第一次交换就有严格模式时，KEXINIT 必须是服务器发的第一个包
        if (c.strict and !c.have_session and c.in.seq != 1) return error.ProtocolError;

        const kex_alg = negotiate("curve25519-sha256,curve25519-sha256@libssh.org", s_kex) orelse return error.NoCommonAlgorithm;
        _ = kex_alg;
        const hk_alg = negotiate(hostkey_algs, s_hostkey) orelse return error.NoCommonAlgorithm;
        const enc_cs = negotiate(cipher_algs, s_enc_cs) orelse return error.NoCommonAlgorithm;
        const enc_sc = negotiate(cipher_algs, s_enc_sc) orelse return error.NoCommonAlgorithm;
        const mac_cs = negotiate(mac_algs, s_mac_cs);
        const mac_sc = negotiate(mac_algs, s_mac_sc);
        if (!listHas(s_comp_cs, "none") or !listHas(s_comp_sc, "none")) return error.NoCommonAlgorithm;
        const chacha = "chacha20-poly1305@openssh.com";
        if ((!std.mem.eql(u8, enc_cs, chacha) and mac_cs == null) or (!std.mem.eql(u8, enc_sc, chacha) and mac_sc == null)) return error.NoCommonAlgorithm;
        // 猜错的话服务器多发的那个包要扔掉；我们只有一种交换算法，猜对就不扔
        var skip_guess = first_follows and !std.mem.startsWith(u8, s_kex, "curve25519-sha256");

        // ECDH
        var secret: [32]u8 = undefined;
        c.random(&secret);
        defer crypto.secureZero(u8, &secret);
        const q_c = X25519.recoverPublicKey(secret);
        var eb: [64]u8 = undefined;
        var ew: W = .{ .b = &eb };
        ew.byte(Msg.kex_ecdh_init);
        ew.str(&q_c);
        try c.writePacket(ew.slice());

        var reply = try c.readPacket();
        if (skip_guess) {
            skip_guess = false;
            reply = try c.readPacket();
        }
        if (reply[0] != Msg.kex_ecdh_reply) return error.ProtocolError;
        var rr: R = .{ .b = reply[1..] };
        const k_s = try rr.str();
        const q_s = try rr.str();
        const sig = try rr.str();
        if (q_s.len != 32) return error.ProtocolError;
        if (k_s.len > c.host_key.len) return error.ProtocolError;
        const shared = X25519.scalarmult(secret, q_s[0..32].*) catch return error.ProtocolError;

        // 交换哈希 H
        var h = Sha256.init(.{});
        hashStr(&h, client_version);
        hashStr(&h, c.serverVersion());
        hashStr(&h, i_c);
        hashStr(&h, i_s);
        hashStr(&h, k_s);
        hashStr(&h, &q_c);
        hashStr(&h, q_s);
        var mb: [40]u8 = undefined;
        var mw: W = .{ .b = &mb };
        mw.mpint(&shared);
        const k_mpint = mw.slice();
        h.update(k_mpint);
        var hh: [32]u8 = undefined;
        h.final(&hh);

        try verifyHostSig(hk_alg, k_s, sig, &hh);
        if (c.have_session) {
            // 重新交换时主机密钥不能变
            if (!std.mem.eql(u8, k_s, c.hostKey())) return error.HostKeyRejected;
        } else {
            if (!c.host_key_check.check(c.host_key_check.ctx, k_s)) return error.HostKeyRejected;
            @memcpy(c.host_key[0..k_s.len], k_s);
            c.host_key_len = k_s.len;
            c.session_id = hh;
        }

        try c.writePacket(&.{Msg.newkeys});
        const nk = try c.readPacket();
        if (nk[0] != Msg.newkeys) return error.ProtocolError;

        // 新密钥
        setupDir(&c.out, enc_cs, mac_cs, k_mpint, &hh, &c.session_id, 'A', 'C', 'E');
        setupDir(&c.in, enc_sc, mac_sc, k_mpint, &hh, &c.session_id, 'B', 'D', 'F');
        if (c.strict) {
            c.out.seq = 0;
            c.in.seq = 0;
        }
        c.have_session = true;
    }

    // ---- 登录

    pub const Signer = struct {
        ctx: ?*anyopaque,
        /// 公钥（SSH 线格式）
        pub_blob: []const u8,
        /// 签名算法名（ssh-ed25519 / rsa-sha2-256 …）
        alg: []const u8,
        /// 对 `data` 签名，写 SSH 线格式的签名（string alg, string sig）到 `out`，返回长度；签不了返回 null
        sign: *const fn (ctx: ?*anyopaque, data: []const u8, alg: []const u8, out: []u8) ?usize,
    };

    pub fn requestUserauth(c: *Conn) Error!void {
        var b: [64]u8 = undefined;
        var w: W = .{ .b = &b };
        w.byte(Msg.service_request);
        w.str("ssh-userauth");
        try c.writePacket(w.slice());
        while (true) {
            const p = try c.readPacket();
            if (p[0] == Msg.service_accept) return;
            return error.ProtocolError;
        }
    }

    pub const AuthResult = enum { success, failure };

    /// 等登录结果；旗帜（banner）跳过。`methods` 收到失败时服务器还允许的方法。
    fn authReply(c: *Conn, methods: ?*[256]u8, methods_len: ?*usize) Error!struct { r: AuthResult, p: []u8 } {
        while (true) {
            const p = try c.readPacket();
            switch (p[0]) {
                Msg.userauth_banner => continue,
                Msg.userauth_success => return .{ .r = .success, .p = p },
                Msg.userauth_failure => {
                    if (methods) |m| {
                        var r: R = .{ .b = p[1..] };
                        const l = try r.str();
                        const n = @min(l.len, m.len);
                        @memcpy(m[0..n], l[0..n]);
                        methods_len.?.* = n;
                    }
                    return .{ .r = .failure, .p = p };
                },
                Msg.userauth_60 => return .{ .r = .failure, .p = p },
                else => return error.ProtocolError,
            }
        }
    }

    /// 先问 "none"：有的服务器直接放行；不放行的话给出允许的方法（逗号分隔）。
    pub fn authNone(c: *Conn, user: []const u8, methods: *[256]u8) Error!?[]const u8 {
        var b: [512]u8 = undefined;
        var w: W = .{ .b = &b };
        w.byte(Msg.userauth_request);
        w.str(user);
        w.str("ssh-connection");
        w.str("none");
        try c.writePacket(w.slice());
        var n: usize = 0;
        const res = try c.authReply(methods, &n);
        if (res.r == .success) return null;
        return methods[0..n];
    }

    pub fn authPassword(c: *Conn, user: []const u8, password: []const u8) Error!bool {
        var b: [1024]u8 = undefined;
        if (user.len + password.len > 900) return false;
        var w: W = .{ .b = &b };
        w.byte(Msg.userauth_request);
        w.str(user);
        w.str("ssh-connection");
        w.str("password");
        w.boolean(false);
        w.str(password);
        try c.writePacket(w.slice());
        crypto.secureZero(u8, &b);
        const res = try c.authReply(null, null);
        return res.r == .success;
    }

    /// 键盘交互（RFC 4256）：每个提示都填 `password`（通常只有一个“Password:”）。
    pub fn authKeyboard(c: *Conn, user: []const u8, password: []const u8) Error!bool {
        var b: [1024]u8 = undefined;
        if (user.len + password.len > 400) return false;
        var w: W = .{ .b = &b };
        w.byte(Msg.userauth_request);
        w.str(user);
        w.str("ssh-connection");
        w.str("keyboard-interactive");
        w.str("");
        w.str("");
        try c.writePacket(w.slice());
        var rounds: usize = 0;
        while (rounds < 8) : (rounds += 1) {
            const res = try c.authReply(null, null);
            if (res.r == .success) return true;
            if (res.p[0] != Msg.userauth_60) return false;
            var r: R = .{ .b = res.p[1..] };
            _ = try r.str(); // name
            _ = try r.str(); // instruction
            _ = try r.str(); // language
            const n = try r.u32be();
            if (n > 4) return false;
            var rw: W = .{ .b = &b };
            rw.byte(Msg.userauth_info_response);
            rw.u32be(n);
            for (0..n) |_| {
                _ = try r.str();
                _ = try r.boolean();
                rw.str(password);
            }
            try c.writePacket(rw.slice());
            crypto.secureZero(u8, &b);
        }
        return false;
    }

    /// 先问服务器认不认这把钥匙（不签名；ssh-agent 签名可能要用户确认，不认的钥匙就别去签）。
    pub fn authPublicKeyOk(c: *Conn, user: []const u8, alg: []const u8, pub_blob: []const u8) Error!bool {
        const gpa = c.gpa;
        const buf = try gpa.alloc(u8, 128 + user.len + alg.len + pub_blob.len);
        defer gpa.free(buf);
        var w: W = .{ .b = buf };
        w.byte(Msg.userauth_request);
        w.str(user);
        w.str("ssh-connection");
        w.str("publickey");
        w.boolean(false);
        w.str(alg);
        w.str(pub_blob);
        try c.writePacket(w.slice());
        const res = try c.authReply(null, null);
        return res.p[0] == Msg.userauth_60;
    }

    /// 公钥登录：带签名去。
    pub fn authPublicKey(c: *Conn, user: []const u8, s: Signer) Error!bool {
        const gpa = c.gpa;
        const need = 256 + user.len + s.pub_blob.len + s.alg.len;
        const data = try gpa.alloc(u8, need);
        defer gpa.free(data);
        var w: W = .{ .b = data };
        w.str(&c.session_id);
        const msg_start = w.n;
        w.byte(Msg.userauth_request);
        w.str(user);
        w.str("ssh-connection");
        w.str("publickey");
        w.boolean(true);
        w.str(s.alg);
        w.str(s.pub_blob);
        var sig: [1200]u8 = undefined;
        const sig_len = s.sign(s.ctx, w.slice(), s.alg, &sig) orelse return false;
        const pkt = try gpa.alloc(u8, w.n - msg_start + 4 + sig_len);
        defer gpa.free(pkt);
        var pw: W = .{ .b = pkt };
        pw.raw(data[msg_start..w.n]);
        pw.str(sig[0..sig_len]);
        try c.writePacket(pw.slice());
        const res = try c.authReply(null, null);
        return res.r == .success;
    }

    /// 用 RSA 钥匙时选哪种签名：服务器说过支持 rsa-sha2-512 / 256 就用，没说默认 256。
    pub fn rsaSigAlg(c: *const Conn) []const u8 {
        const algs = c.server_sig_algs[0..c.server_sig_algs_len];
        if (listHas(algs, "rsa-sha2-512")) return "rsa-sha2-512";
        return "rsa-sha2-256";
    }

    // ---- 通道

    /// 开一个 session 通道，启动 `subsystem`（sftp）。
    pub fn openSubsystem(c: *Conn, subsystem: []const u8) Error!void {
        var b: [128]u8 = undefined;
        var w: W = .{ .b = &b };
        w.byte(Msg.channel_open);
        w.str("session");
        w.u32be(c.chan_local);
        w.u32be(recv_window);
        w.u32be(recv_max_packet);
        try c.writePacket(w.slice());
        while (true) {
            const p = try c.readPacket();
            if (p[0] == Msg.channel_open_failure) return error.ChannelOpenFailed;
            if (p[0] != Msg.channel_open_confirmation) continue;
            var r: R = .{ .b = p[1..] };
            if (try r.u32be() != c.chan_local) return error.ProtocolError;
            c.chan_remote = try r.u32be();
            c.remote_window = try r.u32be();
            c.remote_max_packet = try r.u32be();
            break;
        }
        c.chan_open = true;
        c.local_window = recv_window;
        w = .{ .b = &b };
        w.byte(Msg.channel_request);
        w.u32be(c.chan_remote);
        w.str("subsystem");
        w.boolean(true);
        w.str(subsystem);
        try c.writePacket(w.slice());
        while (true) {
            const p = try c.readChannel();
            switch (p[0]) {
                Msg.channel_success => return,
                Msg.channel_failure => return error.SubsystemFailed,
                else => {},
            }
        }
    }

    /// 读包，把通道上的杂事（数据、窗口、EOF、关闭、对方的请求）处理掉；返回别的包。
    /// 处理了数据的话返回一个只有 channel_data 类型字节的包，调用方看 `c.data`。
    fn readChannel(c: *Conn) Error![]u8 {
        const p = try c.readPacket();
        switch (p[0]) {
            Msg.channel_data, Msg.channel_extended_data => {
                var r: R = .{ .b = p[1..] };
                _ = try r.u32be();
                if (p[0] == Msg.channel_extended_data) _ = try r.u32be();
                const d = try r.str();
                if (d.len > c.local_window) return error.ProtocolError;
                c.local_window -= @intCast(d.len);
                if (p[0] == Msg.channel_data) {
                    // 已经交出去的那段先挪走，免得越积越多
                    if (c.data_off > 0 and c.data_off == c.data.items.len) {
                        c.data.clearRetainingCapacity();
                        c.data_off = 0;
                    }
                    try c.data.appendSlice(c.gpa, d);
                }
                if (c.local_window < recv_window / 2) {
                    var b: [16]u8 = undefined;
                    var w: W = .{ .b = &b };
                    w.byte(Msg.channel_window_adjust);
                    w.u32be(c.chan_remote);
                    w.u32be(recv_window - c.local_window);
                    c.local_window = recv_window;
                    try c.writePacket(w.slice());
                }
            },
            Msg.channel_window_adjust => {
                var r: R = .{ .b = p[1..] };
                _ = try r.u32be();
                c.remote_window += try r.u32be();
            },
            Msg.channel_eof => c.chan_eof = true,
            Msg.channel_close => {
                c.chan_eof = true;
                if (c.chan_open) {
                    c.chan_open = false;
                    var b: [8]u8 = undefined;
                    var w: W = .{ .b = &b };
                    w.byte(Msg.channel_close);
                    w.u32be(c.chan_remote);
                    c.writePacket(w.slice()) catch {};
                }
            },
            Msg.channel_request => {
                var r: R = .{ .b = p[1..] };
                _ = try r.u32be();
                _ = try r.str();
                if (try r.boolean()) {
                    var b: [8]u8 = undefined;
                    var w: W = .{ .b = &b };
                    w.byte(Msg.channel_failure);
                    w.u32be(c.chan_remote);
                    try c.writePacket(w.slice());
                }
            },
            else => return p,
        }
        return p[0..1];
    }

    /// 往通道写数据（按对方的窗口和最大包分段；窗口用完就等对方调整）。
    pub fn channelWrite(c: *Conn, bytes: []const u8) Error!void {
        var rest = bytes;
        while (rest.len > 0) {
            while (c.remote_window == 0) {
                if (!c.chan_open or c.chan_eof) return error.ConnectionClosed;
                _ = try c.readChannel();
            }
            const max = @min(@as(u64, c.remote_max_packet), 32768, c.remote_window);
            const n: usize = @intCast(@min(@as(u64, rest.len), max));
            // payload：类型 + 接收方通道号 + 长度 + 数据；直接写进 sbuf 前面再发
            const hdr = 9;
            var w: W = .{ .b = c.sbuf[0 .. hdr + n] };
            w.byte(Msg.channel_data);
            w.u32be(c.chan_remote);
            w.u32be(@intCast(n));
            w.raw(rest[0..n]);
            // writePacket 用 sbuf 组包：先把 payload 挪到别处
            const tmp = try c.gpa.dupe(u8, w.slice());
            defer c.gpa.free(tmp);
            try c.writePacket(tmp);
            c.remote_window -= n;
            rest = rest[n..];
        }
    }

    /// 从通道读刚好 `out.len` 字节（不够就等）。
    pub fn channelReadExact(c: *Conn, out: []u8) Error!void {
        while (c.data.items.len - c.data_off < out.len) {
            if (c.chan_eof and c.data.items.len - c.data_off < out.len) return error.ConnectionClosed;
            _ = try c.readChannel();
        }
        @memcpy(out, c.data.items[c.data_off..][0..out.len]);
        c.data_off += out.len;
        if (c.data_off == c.data.items.len) {
            c.data.clearRetainingCapacity();
            c.data_off = 0;
        }
    }

    pub fn close(c: *Conn) void {
        var b: [64]u8 = undefined;
        var w: W = .{ .b = &b };
        w.byte(Msg.disconnect);
        w.u32be(11); // SSH_DISCONNECT_BY_APPLICATION
        w.str("bye");
        w.str("");
        c.writePacket(w.slice()) catch {};
    }
};

fn hashStr(h: *Sha256, s: []const u8) void {
    var lb: [4]u8 = undefined;
    std.mem.writeInt(u32, &lb, @intCast(s.len), .big);
    h.update(&lb);
    h.update(s);
}

/// 由 K、H、会话 ID 推出一把钥匙（RFC 4253 7.2），要多长就接着哈希。
fn deriveKey(out: []u8, k_mpint: []const u8, hh: *const [32]u8, sid: *const [32]u8, letter: u8) void {
    var got: usize = 0;
    var block: [32]u8 = undefined;
    var h = Sha256.init(.{});
    h.update(k_mpint);
    h.update(hh);
    h.update(&.{letter});
    h.update(sid);
    h.final(&block);
    var acc: [128]u8 = undefined;
    @memcpy(acc[0..32], &block);
    got = 32;
    while (got < out.len) {
        var h2 = Sha256.init(.{});
        h2.update(k_mpint);
        h2.update(hh);
        h2.update(acc[0..got]);
        h2.final(&block);
        @memcpy(acc[got..][0..32], &block);
        got += 32;
    }
    @memcpy(out, acc[0..out.len]);
    crypto.secureZero(u8, &acc);
}

fn setupDir(d: *Dir, enc: []const u8, mac: ?[]const u8, k: []const u8, hh: *const [32]u8, sid: *const [32]u8, iv_l: u8, key_l: u8, mac_l: u8) void {
    const seq = d.seq;
    d.* = .{ .seq = seq };
    if (std.mem.eql(u8, enc, "chacha20-poly1305@openssh.com")) {
        var key: [64]u8 = undefined;
        deriveKey(&key, k, hh, sid, key_l);
        d.k_main = key[0..32].*;
        d.k_len = key[32..64].*;
        crypto.secureZero(u8, &key);
        d.cipher = .chacha;
        return;
    }
    deriveKey(&d.ctr, k, hh, sid, iv_l);
    if (std.mem.eql(u8, enc, "aes256-ctr")) {
        var key: [32]u8 = undefined;
        deriveKey(&key, k, hh, sid, key_l);
        d.aes = .{ .a256 = Aes256.initEnc(key) };
        d.cipher = .aes256;
        crypto.secureZero(u8, &key);
    } else {
        var key: [16]u8 = undefined;
        deriveKey(&key, k, hh, sid, key_l);
        d.aes = .{ .a128 = Aes128.initEnc(key) };
        d.cipher = .aes128;
        crypto.secureZero(u8, &key);
    }
    deriveKey(&d.mac_key, k, hh, sid, mac_l);
    d.etm = std.mem.endsWith(u8, mac.?, "-etm@openssh.com");
}

// ---------------------------------------------------------------- 主机密钥签名

/// 验证服务器对交换哈希 H 的签名。`k_s` 是主机公钥（线格式），`sig` 是签名（线格式）。
pub fn verifyHostSig(alg: []const u8, k_s: []const u8, sig_blob: []const u8, hh: []const u8) Error!void {
    var kr: R = .{ .b = k_s };
    const key_type = try kr.str();
    var sr: R = .{ .b = sig_blob };
    const sig_alg = try sr.str();
    const sig = try sr.str();
    if (!std.mem.eql(u8, sig_alg, alg)) return error.BadHostKeySignature;
    if (std.mem.eql(u8, alg, "ssh-ed25519")) {
        if (!std.mem.eql(u8, key_type, "ssh-ed25519")) return error.BadHostKeySignature;
        const pk = try kr.str();
        if (pk.len != 32 or sig.len != 64) return error.BadHostKeySignature;
        const key = Ed25519.PublicKey.fromBytes(pk[0..32].*) catch return error.BadHostKeySignature;
        const s = Ed25519.Signature.fromBytes(sig[0..64].*);
        s.verify(hh, key) catch return error.BadHostKeySignature;
        return;
    }
    if (std.mem.eql(u8, alg, "ecdsa-sha2-nistp256")) {
        if (!std.mem.eql(u8, key_type, "ecdsa-sha2-nistp256")) return error.BadHostKeySignature;
        _ = try kr.str(); // "nistp256"
        const q = try kr.str();
        const E = crypto.sign.ecdsa.EcdsaP256Sha256;
        const key = E.PublicKey.fromSec1(q) catch return error.BadHostKeySignature;
        var ir: R = .{ .b = sig };
        var raw: [64]u8 = @splat(0);
        try mpintInto(raw[0..32], try ir.str());
        try mpintInto(raw[32..64], try ir.str());
        const s = E.Signature.fromBytes(raw);
        s.verify(hh, key) catch return error.BadHostKeySignature;
        return;
    }
    if (std.mem.eql(u8, alg, "rsa-sha2-256") or std.mem.eql(u8, alg, "rsa-sha2-512")) {
        if (!std.mem.eql(u8, key_type, "ssh-rsa")) return error.BadHostKeySignature;
        const e = try kr.str();
        const n = try kr.str();
        try verifyRsa(alg, mpintTrim(e), mpintTrim(n), sig, hh);
        return;
    }
    return error.BadHostKeySignature;
}

fn mpintTrim(s: []const u8) []const u8 {
    var t = s;
    while (t.len > 0 and t[0] == 0) t = t[1..];
    return t;
}

/// mpint → 定长大端（前面补 0）。
fn mpintInto(out: []u8, m: []const u8) Error!void {
    const t = mpintTrim(m);
    if (t.len > out.len) return error.BadHostKeySignature;
    @memset(out, 0);
    @memcpy(out[out.len - t.len ..], t);
}

pub fn verifyRsa(alg: []const u8, e: []const u8, n: []const u8, sig: []const u8, msg: []const u8) Error!void {
    const rsa = crypto.Certificate.rsa;
    const pk = rsa.PublicKey.fromBytes(e, n) catch return error.BadHostKeySignature;
    inline for (.{ 256, 384, 512 }) |len| {
        if (n.len == len) {
            if (sig.len > len) return error.BadHostKeySignature;
            var s: [len]u8 = @splat(0);
            @memcpy(s[len - sig.len ..], sig);
            if (std.mem.eql(u8, alg, "rsa-sha2-512"))
                rsa.PKCS1v1_5Signature.verify(len, &s, msg, pk, Sha512) catch return error.BadHostKeySignature
            else
                rsa.PKCS1v1_5Signature.verify(len, &s, msg, pk, Sha256) catch return error.BadHostKeySignature;
            return;
        }
    }
    return error.BadHostKeySignature;
}

/// 主机密钥的 SHA256 指纹，和 OpenSSH 显示的一样（"SHA256:" + 不带填充的 base64）。
pub fn fingerprint(buf: *[64]u8, key_blob: []const u8) []const u8 {
    var d: [32]u8 = undefined;
    Sha256.hash(key_blob, &d, .{});
    @memcpy(buf[0..7], "SHA256:");
    const enc = std.base64.standard_no_pad.Encoder;
    const s = enc.encode(buf[7..], &d);
    return buf[0 .. 7 + s.len];
}

/// 主机密钥的类型名（ssh-ed25519 …）。
pub fn keyType(key_blob: []const u8) []const u8 {
    var r: R = .{ .b = key_blob };
    return r.str() catch "";
}

// ---------------------------------------------------------------- 测试

test "mpint" {
    var b: [16]u8 = undefined;
    var w: W = .{ .b = &b };
    w.mpint(&.{ 0, 0, 0x80, 1 });
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 0, 3, 0, 0x80, 1 }, w.slice());
    w = .{ .b = &b };
    w.mpint(&.{ 0, 0x7f });
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 0, 1, 0x7f }, w.slice());
    w = .{ .b = &b };
    w.mpint(&.{ 0, 0 });
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 0, 0 }, w.slice());
}

test negotiate {
    try std.testing.expectEqualStrings("aes256-ctr", negotiate("chacha20-poly1305@openssh.com,aes256-ctr", "aes128-ctr,aes256-ctr").?);
    try std.testing.expect(negotiate("a,b", "c") == null);
}

test fingerprint {
    var b: [64]u8 = undefined;
    const f = fingerprint(&b, "abc");
    try std.testing.expectEqualStrings("SHA256:ungWv48Bz+pBQUDeXa4iI7ADYaOWF3qctBD/YfIAFa0", f);
}

// 两个 Conn 用内存管道互相对发，验证各种加密下包能来回（不走密钥交换，直接设好同样的密钥）。
test "packet round trip under each cipher" {
    const gpa = std.testing.allocator;
    const Pipe = struct {
        buf: [1 << 20]u8 = undefined,
        len: usize = 0,
        pos: usize = 0,
        fn read(ctx: *anyopaque, out: []u8) anyerror!usize {
            const p: *@This() = @ptrCast(@alignCast(ctx));
            const n = @min(out.len, p.len - p.pos);
            @memcpy(out[0..n], p.buf[p.pos..][0..n]);
            p.pos += n;
            return n;
        }
        fn write(ctx: *anyopaque, b: []const u8) anyerror!void {
            const p: *@This() = @ptrCast(@alignCast(ctx));
            @memcpy(p.buf[p.len..][0..b.len], b);
            p.len += b.len;
        }
    };
    const rnd = struct {
        fn f(b: []u8) void {
            for (b, 0..) |*x, i| x.* = @truncate(i *% 31 +% 7);
        }
    }.f;
    const no_check: HostKeyCheck = .{ .check = struct {
        fn f(_: ?*anyopaque, _: []const u8) bool {
            return true;
        }
    }.f };
    const k = [_]u8{ 0, 0, 0, 2, 0x12, 0x34 };
    var hh: [32]u8 = @splat(9);
    var sid: [32]u8 = @splat(5);
    for ([_][]const u8{ "chacha20-poly1305@openssh.com", "aes256-ctr", "aes128-ctr" }) |enc| {
        for ([_][]const u8{ "hmac-sha2-256", "hmac-sha2-256-etm@openssh.com" }) |mac| {
            const pipe = try gpa.create(Pipe);
            defer gpa.destroy(pipe);
            pipe.* = .{};
            const io: Io = .{ .ctx = pipe, .read = Pipe.read, .write = Pipe.write };
            const a = try Conn.init(gpa, io, rnd, no_check);
            defer a.deinit();
            const b = try Conn.init(gpa, io, rnd, no_check);
            defer b.deinit();
            setupDir(&a.out, enc, mac, &k, &hh, &sid, 'A', 'C', 'E');
            setupDir(&b.in, enc, mac, &k, &hh, &sid, 'A', 'C', 'E');
            var payload: [3000]u8 = undefined;
            for (0..5) |round| {
                const n = 1 + round * 577;
                for (payload[0..n], 0..) |*x, i| x.* = @truncate(i + round);
                payload[0] = 94;
                try a.writePacket(payload[0..n]);
                const got = try b.readRaw();
                try std.testing.expectEqualSlices(u8, payload[0..n], got);
            }
            // 改一个字节：MAC 不对
            payload[0] = 94;
            try a.writePacket(payload[0..40]);
            pipe.buf[pipe.len - 20] ^= 1;
            try std.testing.expectError(error.MacMismatch, b.readRaw());
        }
    }
    _ = &sid;
    _ = &hh;
}
