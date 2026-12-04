//! SSH 用户密钥和 known_hosts：
//! - 读 OpenSSH 私钥文件（openssh-key-v1；ed25519 / ecdsa-sha2-nistp256；不加密或 bcrypt + aes256-ctr 加密）
//! - 用它签名，出 SSH 线格式的签名
//! - ssh-agent 协议（列钥匙、请求签名），收发由调用方做（Windows 上是命名管道）
//! - known_hosts：按主机名（含 [host]:port、逗号列表、通配符、|1| 哈希形式）找主机密钥，判断认识 / 对不上 / 没见过

const std = @import("std");
const crypto = std.crypto;
const ssh = @import("ssh.zig");
const Ed25519 = crypto.sign.Ed25519;
const Ecdsa = crypto.sign.ecdsa.EcdsaP256Sha256;
const Aes256 = crypto.core.aes.Aes256;

pub const KeyError = error{ NotAKey, Unsupported, NeedPassphrase, BadPassphrase };

pub const Key = struct {
    kind: enum { ed25519, ecdsa },
    ed: Ed25519.KeyPair = undefined,
    ec: Ecdsa.KeyPair = undefined,
    pub_blob: [128]u8 = undefined,
    pub_len: usize = 0,

    pub fn public(k: *const Key) []const u8 {
        return k.pub_blob[0..k.pub_len];
    }

    pub fn alg(k: *const Key) []const u8 {
        return switch (k.kind) {
            .ed25519 => "ssh-ed25519",
            .ecdsa => "ecdsa-sha2-nistp256",
        };
    }

    /// 对 `data` 签名，写线格式签名（string alg, string sig）到 `out`，返回长度。
    pub fn sign(k: *const Key, data: []const u8, out: []u8) ?usize {
        var w: ssh.W = .{ .b = out };
        switch (k.kind) {
            .ed25519 => {
                const s = k.ed.sign(data, null) catch return null;
                w.str("ssh-ed25519");
                w.str(&s.toBytes());
            },
            .ecdsa => {
                const s = k.ec.sign(data, null) catch return null;
                const raw = s.toBytes();
                var ib: [80]u8 = undefined;
                var iw: ssh.W = .{ .b = &ib };
                iw.mpint(raw[0..32]);
                iw.mpint(raw[32..64]);
                w.str("ecdsa-sha2-nistp256");
                w.str(iw.slice());
            },
        }
        return w.n;
    }

    pub fn wipe(k: *Key) void {
        crypto.secureZero(u8, std.mem.asBytes(k));
    }
};

/// 解析 OpenSSH 私钥文件的文本。加密的要 `passphrase`（null 时返回 NeedPassphrase）。
pub fn parsePrivate(text: []const u8, passphrase: ?[]const u8) KeyError!Key {
    const begin = "-----BEGIN OPENSSH PRIVATE KEY-----";
    const end = "-----END OPENSSH PRIVATE KEY-----";
    const b = std.mem.indexOf(u8, text, begin) orelse return error.NotAKey;
    const e = std.mem.indexOfPos(u8, text, b, end) orelse return error.NotAKey;
    var b64: [16 * 1024]u8 = undefined;
    var n: usize = 0;
    for (text[b + begin.len .. e]) |c| {
        if (c == '\r' or c == '\n' or c == ' ' or c == '\t') continue;
        if (n >= b64.len) return error.NotAKey;
        b64[n] = c;
        n += 1;
    }
    var raw: [12 * 1024]u8 = undefined;
    defer crypto.secureZero(u8, &raw);
    const dec = std.base64.standard.Decoder;
    const len = dec.calcSizeForSlice(b64[0..n]) catch return error.NotAKey;
    if (len > raw.len) return error.NotAKey;
    dec.decode(raw[0..len], b64[0..n]) catch return error.NotAKey;
    const magic = "openssh-key-v1\x00";
    if (len < magic.len or !std.mem.eql(u8, raw[0..magic.len], magic)) return error.NotAKey;
    var r: ssh.R = .{ .b = raw[magic.len..len] };
    const cipher = r.str() catch return error.NotAKey;
    const kdf = r.str() catch return error.NotAKey;
    const kdfopts = r.str() catch return error.NotAKey;
    const nkeys = r.u32be() catch return error.NotAKey;
    if (nkeys != 1) return error.Unsupported;
    _ = r.str() catch return error.NotAKey; // 公钥
    const priv_c = r.str() catch return error.NotAKey;
    // priv 在 raw 里，可以原地解密
    const priv: []u8 = raw[magic.len + (priv_c.ptr - raw[magic.len..].ptr) ..][0..priv_c.len];
    if (std.mem.eql(u8, cipher, "none")) {
        if (!std.mem.eql(u8, kdf, "none")) return error.Unsupported;
    } else if (std.mem.eql(u8, cipher, "aes256-ctr")) {
        if (!std.mem.eql(u8, kdf, "bcrypt")) return error.Unsupported;
        const pass = passphrase orelse return error.NeedPassphrase;
        var kr: ssh.R = .{ .b = kdfopts };
        const salt = kr.str() catch return error.NotAKey;
        const rounds = kr.u32be() catch return error.NotAKey;
        if (rounds == 0 or rounds > 1000) return error.Unsupported;
        var kiv: [48]u8 = undefined;
        defer crypto.secureZero(u8, &kiv);
        crypto.pwhash.bcrypt.opensshKdf(pass, salt, &kiv, rounds) catch return error.BadPassphrase;
        if (priv.len % 16 != 0) return error.NotAKey;
        const ctx = Aes256.initEnc(kiv[0..32].*);
        crypto.core.modes.ctr(@TypeOf(ctx), ctx, priv, priv, kiv[32..48].*, .big);
    } else return error.Unsupported;

    var pr: ssh.R = .{ .b = priv };
    const c1 = pr.u32be() catch return error.NotAKey;
    const c2 = pr.u32be() catch return error.NotAKey;
    if (c1 != c2) return if (passphrase != null) error.BadPassphrase else error.NotAKey;
    const typ = pr.str() catch return error.NotAKey;
    var k: Key = .{ .kind = .ed25519 };
    var pw: ssh.W = .{ .b = &k.pub_blob };
    if (std.mem.eql(u8, typ, "ssh-ed25519")) {
        const pk = pr.str() catch return error.NotAKey;
        const sk = pr.str() catch return error.NotAKey;
        if (pk.len != 32 or sk.len != 64) return error.NotAKey;
        const secret = Ed25519.SecretKey.fromBytes(sk[0..64].*) catch return error.NotAKey;
        k.ed = Ed25519.KeyPair.fromSecretKey(secret) catch return error.NotAKey;
        pw.str("ssh-ed25519");
        pw.str(pk);
    } else if (std.mem.eql(u8, typ, "ecdsa-sha2-nistp256")) {
        const curve = pr.str() catch return error.NotAKey;
        if (!std.mem.eql(u8, curve, "nistp256")) return error.Unsupported;
        const q = pr.str() catch return error.NotAKey;
        const d = pr.str() catch return error.NotAKey;
        var dd: [32]u8 = @splat(0);
        var t = d;
        while (t.len > 0 and t[0] == 0) t = t[1..];
        if (t.len > 32 or q.len != 65) return error.NotAKey;
        @memcpy(dd[32 - t.len ..], t);
        defer crypto.secureZero(u8, &dd);
        const secret = Ecdsa.SecretKey.fromBytes(dd) catch return error.NotAKey;
        k.ec = Ecdsa.KeyPair.fromSecretKey(secret) catch return error.NotAKey;
        k.kind = .ecdsa;
        pw.str("ecdsa-sha2-nistp256");
        pw.str("nistp256");
        pw.str(q);
    } else return error.Unsupported;
    k.pub_len = pw.n;
    return k;
}

// ---------------------------------------------------------------- ssh-agent

pub const agent = struct {
    pub const request_identities = 11;
    pub const identities_answer = 12;
    pub const sign_request = 13;
    pub const sign_response = 14;
    pub const flag_rsa_sha2_256 = 2;
    pub const flag_rsa_sha2_512 = 4;

    /// 列钥匙的请求（含长度前缀）。
    pub const list_request = [_]u8{ 0, 0, 0, 1, request_identities };

    /// 解析列钥匙的回复（不含长度前缀），每把钥匙调一次 `each(blob, comment)`。
    pub fn parseIdentities(resp: []const u8, ctx: anytype, comptime each: fn (@TypeOf(ctx), []const u8, []const u8) void) bool {
        var r: ssh.R = .{ .b = resp };
        if ((r.byte() catch return false) != identities_answer) return false;
        const n = r.u32be() catch return false;
        for (0..n) |_| {
            const blob = r.str() catch return false;
            const comment = r.str() catch return false;
            each(ctx, blob, comment);
        }
        return true;
    }

    /// 签名请求（含长度前缀）写进 `out`，返回长度。
    pub fn signRequest(out: []u8, key_blob: []const u8, data: []const u8, alg: []const u8) ?usize {
        if (out.len < 32 + key_blob.len + data.len) return null;
        var w: ssh.W = .{ .b = out };
        w.u32be(0);
        w.byte(sign_request);
        w.str(key_blob);
        w.str(data);
        var flags: u32 = 0;
        if (std.mem.eql(u8, alg, "rsa-sha2-256")) flags = flag_rsa_sha2_256;
        if (std.mem.eql(u8, alg, "rsa-sha2-512")) flags = flag_rsa_sha2_512;
        w.u32be(flags);
        std.mem.writeInt(u32, out[0..4], @intCast(w.n - 4), .big);
        return w.n;
    }

    /// 签名回复（不含长度前缀）里的签名（线格式）。
    pub fn parseSignature(resp: []const u8) ?[]const u8 {
        var r: ssh.R = .{ .b = resp };
        if ((r.byte() catch return null) != sign_response) return null;
        return r.str() catch null;
    }
};

// ---------------------------------------------------------------- known_hosts

pub const HostStatus = enum { known, mismatch, unknown };

/// known_hosts 里写主机名的样子：端口 22 写主机名，其他写 [host]:port。
pub fn hostField(buf: []u8, host: []const u8, port: u16) []const u8 {
    if (port == 22) return std.fmt.bufPrint(buf, "{s}", .{host}) catch host;
    return std.fmt.bufPrint(buf, "[{s}]:{d}", .{ host, port }) catch host;
}

fn glob(pat: []const u8, s: []const u8) bool {
    if (pat.len == 0) return s.len == 0;
    switch (pat[0]) {
        '*' => {
            var i: usize = 0;
            while (i <= s.len) : (i += 1) if (glob(pat[1..], s[i..])) return true;
            return false;
        },
        '?' => return s.len > 0 and glob(pat[1..], s[1..]),
        else => return s.len > 0 and std.ascii.toLower(pat[0]) == std.ascii.toLower(s[0]) and glob(pat[1..], s[1..]),
    }
}

/// 一行的主机字段（逗号分隔，可带 ! 否定）配不配 `name`。
fn hostsMatch(field: []const u8, name: []const u8) bool {
    if (std.mem.startsWith(u8, field, "|1|")) {
        var it = std.mem.splitScalar(u8, field[3..], '|');
        const salt_b64 = it.next() orelse return false;
        const hash_b64 = it.next() orelse return false;
        var salt: [64]u8 = undefined;
        var want: [20]u8 = undefined;
        const d = std.base64.standard.Decoder;
        const sl = d.calcSizeForSlice(salt_b64) catch return false;
        if (sl > salt.len) return false;
        d.decode(salt[0..sl], salt_b64) catch return false;
        if ((d.calcSizeForSlice(hash_b64) catch return false) != 20) return false;
        d.decode(&want, hash_b64) catch return false;
        var got: [20]u8 = undefined;
        crypto.auth.hmac.HmacSha1.create(&got, name, salt[0..sl]);
        return std.mem.eql(u8, &got, &want);
    }
    var matched = false;
    var it = std.mem.splitScalar(u8, field, ',');
    while (it.next()) |p| {
        if (p.len > 0 and p[0] == '!') {
            if (glob(p[1..], name)) return false;
        } else if (glob(p, name)) matched = true;
    }
    return matched;
}

/// 在 known_hosts 的内容里查 `host:port` 的这把主机密钥。
pub fn checkKnownHosts(text: []const u8, host: []const u8, port: u16, key_blob: []const u8) HostStatus {
    var nb: [300]u8 = undefined;
    const name = hostField(&nb, host, port);
    var status: HostStatus = .unknown;
    const want_type = ssh.keyType(key_blob);
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        var f = std.mem.tokenizeAny(u8, line, " \t");
        var hosts = f.next() orelse continue;
        var revoked = false;
        if (hosts[0] == '@') {
            if (std.mem.eql(u8, hosts, "@revoked")) revoked = true else continue; // @cert-authority 不支持
            hosts = f.next() orelse continue;
        }
        const typ = f.next() orelse continue;
        const b64 = f.next() orelse continue;
        if (!hostsMatch(hosts, name)) continue;
        var blob: [2048]u8 = undefined;
        const d = std.base64.standard.Decoder;
        const bl = d.calcSizeForSlice(b64) catch continue;
        if (bl > blob.len) continue;
        d.decode(blob[0..bl], b64) catch continue;
        const same = std.mem.eql(u8, blob[0..bl], key_blob);
        if (revoked) {
            if (same) return .mismatch;
            continue;
        }
        if (same) {
            status = .known;
        } else if (std.mem.eql(u8, typ, want_type) and status != .known) {
            // 同一种密钥却不一样：可能被冒充。别的类型的记录不算（服务器有好几把钥匙）
            status = .mismatch;
        }
    }
    return status;
}

/// known_hosts 的一行（含换行）："[host]:port 类型 base64\n"
pub fn knownHostsLine(buf: []u8, host: []const u8, port: u16, key_blob: []const u8) ?[]const u8 {
    var nb: [300]u8 = undefined;
    const name = hostField(&nb, host, port);
    const typ = ssh.keyType(key_blob);
    const e = std.base64.standard.Encoder;
    const need = name.len + typ.len + e.calcSize(key_blob.len) + 3;
    if (need > buf.len) return null;
    var n: usize = 0;
    @memcpy(buf[n..][0..name.len], name);
    n += name.len;
    buf[n] = ' ';
    n += 1;
    @memcpy(buf[n..][0..typ.len], typ);
    n += typ.len;
    buf[n] = ' ';
    n += 1;
    n += e.encode(buf[n..], key_blob).len;
    buf[n] = '\n';
    return buf[0 .. n + 1];
}

// ---------------------------------------------------------------- 测试

const test_plain =
    \\-----BEGIN OPENSSH PRIVATE KEY-----
    \\b3BlbnNzaC1rZXktdjEAAAAABG5vbmUAAAAEbm9uZQAAAAAAAAABAAAAMwAAAAtz
    \\c2gtZWQyNTUxOQAAACADoQe/884Qvh1w3RjnS8CZZ+TWMJulDV8d3IZkElUxuAAA
    \\AIjrdMwW63TMFgAAAAtzc2gtZWQyNTUxOQAAACADoQe/884Qvh1w3RjnS8CZZ+TW
    \\MJulDV8d3IZkElUxuAAAAEAAAQIDBAUGBwgJCgsMDQ4PEBESExQVFhcYGRobHB0e
    \\HwOhB7/zzhC+HXDdGOdLwJln5NYwm6UNXx3chmQSVTG4AAAAAAECAwQF
    \\-----END OPENSSH PRIVATE KEY-----
;
const test_enc =
    \\-----BEGIN OPENSSH PRIVATE KEY-----
    \\b3BlbnNzaC1rZXktdjEAAAAACmFlczI1Ni1jdHIAAAAGYmNyeXB0AAAAGAAAABD+
    \\k6aQAU7IP53yfZnpoTzIAAAAEAAAAAEAAAAzAAAAC3NzaC1lZDI1NTE5AAAAIAOh
    \\B7/zzhC+HXDdGOdLwJln5NYwm6UNXx3chmQSVTG4AAAAkFTZX8REpuoP4s5o+fIx
    \\B10iR/vJ4S5gbwAMQ0LNb/QQ2vkxIU3g3yTzF/O30rGBS91uHlwsm2MB+M+YZXT1
    \\XO2kdFBuvRSOQdoHyV7M9BtBGaauoaxN+qhXKVQhFMaxoOCg3vRVSrC9H4DLKcGx
    \\UmlifAQVUvTPvQJBt+oiSFbrZpOOV2IQGBFHfMfkwh/lMw==
    \\-----END OPENSSH PRIVATE KEY-----
;
const test_ecdsa =
    \\-----BEGIN OPENSSH PRIVATE KEY-----
    \\b3BlbnNzaC1rZXktdjEAAAAABG5vbmUAAAAEbm9uZQAAAAAAAAABAAAAaAAAABNl
    \\Y2RzYS1zaGEyLW5pc3RwMjU2AAAACG5pc3RwMjU2AAAAQQQ+16KOxkjtzl1bfiUv
    \\ayqvu0SDURSiSzyqj3EPZJk7wlcRo0zckikIC2OfCZd/63ypHszhZJv+qK2Fxysg
    \\at5+AAAAiOb8bqHm/G6hAAAAE2VjZHNhLXNoYTItbmlzdHAyNTYAAAAIbmlzdHAy
    \\NTYAAABBBD7Xoo7GSO3OXVt+JS9rKq+7RINRFKJLPKqPcQ9kmTvCVxGjTNySKQgL
    \\Y58Jl3/rfKkezOFkm/6orYXHKyBq3n4AAAAJAKtUqYzrHwrSAAAAAAECAwQFBgc=
    \\-----END OPENSSH PRIVATE KEY-----
;
const test_pub_b64 = "AAAAC3NzaC1lZDI1NTE5AAAAIAOhB7/zzhC+HXDdGOdLwJln5NYwm6UNXx3chmQSVTG4";
const test_epub_b64 = "AAAAE2VjZHNhLXNoYTItbmlzdHAyNTYAAAAIbmlzdHAyNTYAAABBBD7Xoo7GSO3OXVt+JS9rKq+7RINRFKJLPKqPcQ9kmTvCVxGjTNySKQgLY58Jl3/rfKkezOFkm/6orYXHKyBq3n4=";

fn b64dec(buf: []u8, s: []const u8) []u8 {
    const d = std.base64.standard.Decoder;
    const n = d.calcSizeForSlice(s) catch unreachable;
    d.decode(buf[0..n], s) catch unreachable;
    return buf[0..n];
}

test "parse ed25519 keys and sign" {
    var pb: [128]u8 = undefined;
    const want_pub = b64dec(&pb, test_pub_b64);
    var k = try parsePrivate(test_plain, null);
    try std.testing.expectEqualSlices(u8, want_pub, k.public());
    var sig: [128]u8 = undefined;
    const n = k.sign("hello", &sig).?;
    var r: ssh.R = .{ .b = sig[0..n] };
    try std.testing.expectEqualStrings("ssh-ed25519", try r.str());
    var want_sig: [64]u8 = undefined;
    _ = try std.fmt.hexToBytes(&want_sig, "e1a7fca94a835127885b99e2eba733d6ee5bf5dc463ed8385eb6f1dcaa1117c0f151750a10f46f5b3796a91203578f702c85c67c334b5689a516284d499f710f");
    try std.testing.expectEqualSlices(u8, &want_sig, try r.str());

    try std.testing.expectError(error.NeedPassphrase, parsePrivate(test_enc, null));
    try std.testing.expectError(error.BadPassphrase, parsePrivate(test_enc, "nope"));
    const k2 = try parsePrivate(test_enc, "hunter2");
    try std.testing.expectEqualSlices(u8, want_pub, k2.public());
    try std.testing.expectError(error.NotAKey, parsePrivate("hello", null));
}

test "parse ecdsa key, signature verifies" {
    var pb: [128]u8 = undefined;
    const want_pub = b64dec(&pb, test_epub_b64);
    const k = try parsePrivate(test_ecdsa, null);
    try std.testing.expectEqualSlices(u8, want_pub, k.public());
    var sig: [128]u8 = undefined;
    const n = k.sign("data", &sig).?;
    try ssh.verifyHostSig("ecdsa-sha2-nistp256", k.public(), sig[0..n], "data");
}

test checkKnownHosts {
    var pb: [128]u8 = undefined;
    const key = b64dec(&pb, test_pub_b64);
    var eb: [128]u8 = undefined;
    const ekey = b64dec(&eb, test_epub_b64);
    const kh =
        "# comment\n" ++
        "other.org ssh-ed25519 " ++ test_epub_b64 ++ "\n" ++
        "example.com,10.0.0.1 ssh-ed25519 " ++ test_pub_b64 ++ "\n" ++
        "|1|AAECAwQFBgcICQoLDA0ODxAREhM=|Wgcx+Fm+LmaWwC7rQ80eIf2uHe0= ssh-ed25519 " ++ test_pub_b64 ++ "\n" ++
        "*.wild.net,!bad.wild.net ecdsa-sha2-nistp256 " ++ test_epub_b64 ++ "\n";
    try std.testing.expectEqual(HostStatus.known, checkKnownHosts(kh, "example.com", 22, key));
    try std.testing.expectEqual(HostStatus.known, checkKnownHosts(kh, "EXAMPLE.com", 22, key));
    try std.testing.expectEqual(HostStatus.known, checkKnownHosts(kh, "10.0.0.1", 22, key));
    try std.testing.expectEqual(HostStatus.unknown, checkKnownHosts(kh, "example.com", 22, ekey)); // 别的类型没记录
    try std.testing.expectEqual(HostStatus.known, checkKnownHosts(kh, "example.com", 2222, key)); // 哈希形式
    try std.testing.expectEqual(HostStatus.unknown, checkKnownHosts(kh, "example.com", 2223, key));
    try std.testing.expectEqual(HostStatus.mismatch, checkKnownHosts(kh, "other.org", 22, key));
    try std.testing.expectEqual(HostStatus.known, checkKnownHosts(kh, "a.wild.net", 22, ekey));
    try std.testing.expectEqual(HostStatus.unknown, checkKnownHosts(kh, "bad.wild.net", 22, ekey));
    var lb: [256]u8 = undefined;
    const line = knownHostsLine(&lb, "h.io", 2200, key).?;
    try std.testing.expectEqualStrings("[h.io]:2200 ssh-ed25519 " ++ test_pub_b64 ++ "\n", line);
    try std.testing.expectEqual(HostStatus.known, checkKnownHosts(line, "h.io", 2200, key));
}

test "agent messages" {
    var b: [128]u8 = undefined;
    const n = agent.signRequest(&b, "KEY", "DATA", "rsa-sha2-512").?;
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 0, 20, 13, 0, 0, 0, 3, 'K', 'E', 'Y', 0, 0, 0, 4, 'D', 'A', 'T', 'A', 0, 0, 0, 4 }, b[0..n]);
    const resp = [_]u8{ 12, 0, 0, 0, 1, 0, 0, 0, 2, 'a', 'b', 0, 0, 0, 1, 'c' };
    var count: usize = 0;
    try std.testing.expect(agent.parseIdentities(&resp, &count, struct {
        fn f(c: *usize, blob: []const u8, comment: []const u8) void {
            std.testing.expectEqualStrings("ab", blob) catch unreachable;
            std.testing.expectEqualStrings("c", comment) catch unreachable;
            c.* += 1;
        }
    }.f));
    try std.testing.expectEqual(@as(usize, 1), count);
}
