//! SFTP 客户端（draft-ietf-secsh-filexfer-02，即 OpenSSH 用的版本 3），跑在 `ssh.Conn` 的 sftp 子系统上。
//! 下载、上传都是流水线：一次发出多个 READ / WRITE 请求，再按顺序收回复，延迟高的链接上也能跑满带宽。

const std = @import("std");
pub const ssh = @import("ssh.zig");
pub const sshkey = @import("sshkey.zig");

pub const Error = ssh.Error || error{ SftpFailure, NoSuchFile, PermissionDenied, BadMessage, Unsupported, WriteFailed, ReadFailed };

const T = struct {
    const init = 1;
    const version = 2;
    const open = 3;
    const close = 4;
    const read = 5;
    const write = 6;
    const lstat = 7;
    const fstat = 8;
    const setstat = 9;
    const opendir = 11;
    const readdir = 12;
    const remove = 13;
    const mkdir = 14;
    const rmdir = 15;
    const realpath = 16;
    const stat = 17;
    const rename = 18;
    const extended = 200;
    const status = 101;
    const handle = 102;
    const data = 103;
    const name = 104;
    const attrs = 105;
};

pub const Status = struct {
    pub const ok = 0;
    pub const eof = 1;
    pub const no_such_file = 2;
    pub const permission_denied = 3;
    pub const failure = 4;
    pub const bad_message = 5;
    pub const op_unsupported = 8;
};

pub const OpenFlags = struct {
    pub const read: u32 = 1;
    pub const write: u32 = 2;
    pub const append: u32 = 4;
    pub const creat: u32 = 8;
    pub const trunc: u32 = 0x10;
    pub const excl: u32 = 0x20;
};

const A = struct {
    const size = 1;
    const uidgid = 2;
    const permissions = 4;
    const acmodtime = 8;
    const extended = 0x80000000;
};

pub const Attrs = struct {
    size: ?u64 = null,
    perms: ?u32 = null,
    mtime: ?u32 = null,
    atime: ?u32 = null,

    pub fn isDir(a: Attrs) bool {
        const p = a.perms orelse return false;
        return p & 0o170000 == 0o040000;
    }
    pub fn isLink(a: Attrs) bool {
        const p = a.perms orelse return false;
        return p & 0o170000 == 0o120000;
    }
};

pub const Entry = struct {
    name: []const u8,
    attrs: Attrs,
};

fn parseAttrs(r: *ssh.R) Error!Attrs {
    const flags = try r.u32be();
    var a: Attrs = .{};
    if (flags & A.size != 0) a.size = try r.u64be();
    if (flags & A.uidgid != 0) {
        _ = try r.u32be();
        _ = try r.u32be();
    }
    if (flags & A.permissions != 0) a.perms = try r.u32be();
    if (flags & A.acmodtime != 0) {
        a.atime = try r.u32be();
        a.mtime = try r.u32be();
    }
    if (flags & A.extended != 0) {
        const n = try r.u32be();
        for (0..n) |_| {
            _ = try r.str();
            _ = try r.str();
        }
    }
    return a;
}

fn writeAttrs(w: *ssh.W, a: Attrs) void {
    var flags: u32 = 0;
    if (a.size != null) flags |= A.size;
    if (a.perms != null) flags |= A.permissions;
    if (a.mtime != null) flags |= A.acmodtime;
    w.u32be(flags);
    if (a.size) |s| w.u64be(s);
    if (a.perms) |p| w.u32be(p);
    if (a.mtime) |m| {
        w.u32be(a.atime orelse m);
        w.u32be(m);
    }
}

/// 每个 READ / WRITE 请求的大小。OpenSSH 的 sftp-server 一次最多给 256 KiB，但 32 KiB 哪个服务器都认。
pub const chunk = 32 * 1024;
/// 流水线深度：同时在路上的请求数。
const depth = 32;

pub const Client = struct {
    conn: *ssh.Conn,
    gpa: std.mem.Allocator,
    next_id: u32 = 1,
    /// 收到的回复包（不含长度字段）；下一次 recv 前有效
    pkt: std.ArrayList(u8) = .empty,
    /// 服务器支持 posix-rename@openssh.com（能覆盖已有文件）
    posix_rename: bool = false,
    /// 最后一次失败的服务器消息（给界面显示）
    last_msg: [256]u8 = undefined,
    last_msg_len: usize = 0,

    pub fn init(gpa: std.mem.Allocator, conn: *ssh.Conn) Error!Client {
        var c: Client = .{ .conn = conn, .gpa = gpa };
        errdefer c.pkt.deinit(gpa);
        var b: [16]u8 = undefined;
        var w: ssh.W = .{ .b = &b };
        w.u32be(5);
        w.byte(T.init);
        w.u32be(3);
        try conn.channelWrite(w.slice());
        const p = try c.recv();
        if (p[0] != T.version) return error.BadMessage;
        var r: ssh.R = .{ .b = p[1..] };
        _ = try r.u32be();
        while (r.i < r.b.len) {
            const n = try r.str();
            _ = try r.str();
            if (std.mem.eql(u8, n, "posix-rename@openssh.com")) c.posix_rename = true;
        }
        return c;
    }

    pub fn deinit(c: *Client) void {
        c.pkt.deinit(c.gpa);
    }

    pub fn lastMessage(c: *const Client) []const u8 {
        return c.last_msg[0..c.last_msg_len];
    }

    fn recv(c: *Client) Error![]const u8 {
        var lb: [4]u8 = undefined;
        try c.conn.channelReadExact(&lb);
        const n = std.mem.readInt(u32, &lb, .big);
        if (n == 0 or n > 512 * 1024) return error.BadMessage;
        try c.pkt.resize(c.gpa, n);
        try c.conn.channelReadExact(c.pkt.items);
        return c.pkt.items;
    }

    /// 发一个请求：`body` 是类型字节之后、id 之后的部分。返回请求 id。
    fn sendReq(c: *Client, typ: u8, body: []const u8) Error!u32 {
        const id = c.next_id;
        c.next_id +%= 1;
        const buf = try c.gpa.alloc(u8, 9 + body.len);
        defer c.gpa.free(buf);
        var w: ssh.W = .{ .b = buf };
        w.u32be(@intCast(5 + body.len));
        w.byte(typ);
        w.u32be(id);
        w.raw(body);
        try c.conn.channelWrite(w.slice());
        return id;
    }

    /// 收回复，核对 id；返回类型字节之后、id 之后的读取器和类型。
    fn reply(c: *Client, id: u32) Error!struct { t: u8, r: ssh.R } {
        const p = try c.recv();
        var r: ssh.R = .{ .b = p[1..] };
        const rid = try r.u32be();
        if (rid != id) return error.BadMessage;
        return .{ .t = p[0], .r = r };
    }

    fn statusError(c: *Client, r: *ssh.R) Error {
        const code = r.u32be() catch return error.BadMessage;
        const msg = r.str() catch "";
        const n = @min(msg.len, c.last_msg.len);
        @memcpy(c.last_msg[0..n], msg[0..n]);
        c.last_msg_len = n;
        return switch (code) {
            Status.no_such_file => error.NoSuchFile,
            Status.permission_denied => error.PermissionDenied,
            Status.op_unsupported => error.Unsupported,
            Status.bad_message => error.BadMessage,
            else => error.SftpFailure,
        };
    }

    fn expectStatusOk(c: *Client, id: u32) Error!void {
        var rep = try c.reply(id);
        if (rep.t != T.status) return error.BadMessage;
        var r2 = rep.r;
        const code = try r2.u32be();
        if (code == Status.ok) return;
        return c.statusError(&rep.r);
    }

    fn pathReq(c: *Client, typ: u8, path: []const u8) Error!u32 {
        const buf = try c.gpa.alloc(u8, 4 + path.len);
        defer c.gpa.free(buf);
        var w: ssh.W = .{ .b = buf };
        w.str(path);
        return c.sendReq(typ, w.slice());
    }

    /// 规范化路径（"." 就是登录后的主目录）。结果由调用方释放。
    pub fn realpath(c: *Client, path: []const u8) Error![]u8 {
        const id = try c.pathReq(T.realpath, path);
        var rep = try c.reply(id);
        if (rep.t == T.status) return c.statusError(&rep.r);
        if (rep.t != T.name) return error.BadMessage;
        if (try rep.r.u32be() < 1) return error.BadMessage;
        return c.gpa.dupe(u8, try rep.r.str());
    }

    pub fn stat(c: *Client, path: []const u8) Error!Attrs {
        const id = try c.pathReq(T.stat, path);
        var rep = try c.reply(id);
        if (rep.t == T.status) return c.statusError(&rep.r);
        if (rep.t != T.attrs) return error.BadMessage;
        return parseAttrs(&rep.r);
    }

    fn handleReply(c: *Client, id: u32, out: *[256]u8) Error![]const u8 {
        var rep = try c.reply(id);
        if (rep.t == T.status) return c.statusError(&rep.r);
        if (rep.t != T.handle) return error.BadMessage;
        const h = try rep.r.str();
        if (h.len > out.len) return error.BadMessage;
        @memcpy(out[0..h.len], h);
        return out[0..h.len];
    }

    fn closeHandle(c: *Client, h: []const u8) Error!void {
        var b: [264]u8 = undefined;
        var w: ssh.W = .{ .b = &b };
        w.str(h);
        const id = try c.sendReq(T.close, w.slice());
        try c.expectStatusOk(id);
    }

    /// 列目录（不含 . 和 ..）。名字和切片由 `arena` 分配。
    pub fn list(c: *Client, arena: std.mem.Allocator, path: []const u8) Error![]Entry {
        var hb: [256]u8 = undefined;
        const h = try c.handleReply(try c.pathReq(T.opendir, path), &hb);
        var out: std.ArrayList(Entry) = .empty;
        var hw_buf: [264]u8 = undefined;
        while (true) {
            var w: ssh.W = .{ .b = &hw_buf };
            w.str(h);
            const id = try c.sendReq(T.readdir, w.slice());
            var rep = try c.reply(id);
            if (rep.t == T.status) {
                var r2 = rep.r;
                if (try r2.u32be() == Status.eof) break;
                c.closeHandle(h) catch {};
                return c.statusError(&rep.r);
            }
            if (rep.t != T.name) return error.BadMessage;
            const n = try rep.r.u32be();
            for (0..n) |_| {
                const name = try rep.r.str();
                _ = try rep.r.str(); // longname
                const a = try parseAttrs(&rep.r);
                if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) continue;
                try out.append(arena, .{ .name = try arena.dupe(u8, name), .attrs = a });
            }
        }
        try c.closeHandle(h);
        return out.toOwnedSlice(arena);
    }

    pub fn remove(c: *Client, path: []const u8) Error!void {
        try c.expectStatusOk(try c.pathReq(T.remove, path));
    }

    pub fn rmdir(c: *Client, path: []const u8) Error!void {
        try c.expectStatusOk(try c.pathReq(T.rmdir, path));
    }

    pub fn mkdir(c: *Client, path: []const u8) Error!void {
        const buf = try c.gpa.alloc(u8, 8 + path.len);
        defer c.gpa.free(buf);
        var w: ssh.W = .{ .b = buf };
        w.str(path);
        w.u32be(0);
        try c.expectStatusOk(try c.sendReq(T.mkdir, w.slice()));
    }

    pub fn rename(c: *Client, from: []const u8, to: []const u8) Error!void {
        const buf = try c.gpa.alloc(u8, 64 + from.len + to.len);
        defer c.gpa.free(buf);
        var w: ssh.W = .{ .b = buf };
        w.str(from);
        w.str(to);
        try c.expectStatusOk(try c.sendReq(T.rename, w.slice()));
    }

    /// 改文件的修改时间（上传后保留原时间）。
    pub fn setMtime(c: *Client, path: []const u8, mtime: u32) Error!void {
        const buf = try c.gpa.alloc(u8, 32 + path.len);
        defer c.gpa.free(buf);
        var w: ssh.W = .{ .b = buf };
        w.str(path);
        writeAttrs(&w, .{ .mtime = mtime });
        try c.expectStatusOk(try c.sendReq(T.setstat, w.slice()));
    }

    /// 下载整个文件，数据按顺序交给 `sink`；`progress` 每收到一块调一次（可以返回 false 取消）。
    pub fn download(
        c: *Client,
        path: []const u8,
        ctx: anytype,
        comptime sink: fn (@TypeOf(ctx), []const u8) anyerror!void,
        comptime progress: fn (@TypeOf(ctx), u64) bool,
    ) Error!u64 {
        var hb: [256]u8 = undefined;
        var ob: [264]u8 = undefined;
        var ow: ssh.W = .{ .b = &ob };
        const pbuf = try c.gpa.alloc(u8, 12 + path.len);
        defer c.gpa.free(pbuf);
        var pw: ssh.W = .{ .b = pbuf };
        pw.str(path);
        pw.u32be(OpenFlags.read);
        pw.u32be(0);
        const h = try c.handleReply(try c.sendReq(T.open, pw.slice()), &hb);
        ow.str(h);
        defer c.closeHandle(h) catch {};

        // 请求按偏移依次发出，回复按 id 顺序回来（服务器按顺序处理）
        var ids: [depth]u32 = undefined;
        var offs: [depth]u64 = undefined;
        var head: usize = 0; // 最早还没收的
        var inflight: usize = 0;
        var next_off: u64 = 0;
        var got: u64 = 0;
        var eof = false;
        var rb: [300]u8 = undefined;
        while (true) {
            while (!eof and inflight < depth) {
                var w: ssh.W = .{ .b = &rb };
                w.str(h);
                w.u64be(next_off);
                w.u32be(chunk);
                const slot = (head + inflight) % depth;
                ids[slot] = try c.sendReq(T.read, w.slice());
                offs[slot] = next_off;
                next_off += chunk;
                inflight += 1;
            }
            if (inflight == 0) break;
            var rep = try c.reply(ids[head]);
            const off = offs[head];
            head = (head + 1) % depth;
            inflight -= 1;
            if (rep.t == T.status) {
                var r2 = rep.r;
                if (try r2.u32be() == Status.eof) {
                    eof = true;
                    continue;
                }
                return c.statusError(&rep.r);
            }
            if (rep.t != T.data) return error.BadMessage;
            const d = try rep.r.str();
            if (off != got) {
                // 前面有一块提前到了文件尾，后面的数据不该再有
                if (d.len == 0) continue;
                return error.BadMessage;
            }
            if (d.len < chunk) {
                // 短读：服务器只给了一部分，剩下的补一个请求，后面已发的作废
                if (d.len == 0) {
                    eof = true;
                    continue;
                }
                sink(ctx, d) catch return error.WriteFailed;
                got += d.len;
                if (!progress(ctx, got)) return error.WriteFailed;
                // 把还在路上的请求都收掉（它们的偏移已经不对），从 got 处重新发
                while (inflight > 0) {
                    var rr = try c.reply(ids[head]);
                    head = (head + 1) % depth;
                    inflight -= 1;
                    if (rr.t == T.data) {
                        const dd = try rr.r.str();
                        _ = dd;
                    }
                }
                next_off = got;
                continue;
            }
            sink(ctx, d) catch return error.WriteFailed;
            got += d.len;
            if (!progress(ctx, got)) return error.WriteFailed;
        }
        return got;
    }

    /// 上传：从 `source` 读（返回 0 表示读完），流水线 WRITE；目标存在就覆盖。
    pub fn upload(
        c: *Client,
        path: []const u8,
        ctx: anytype,
        comptime source: fn (@TypeOf(ctx), []u8) anyerror!usize,
        comptime progress: fn (@TypeOf(ctx), u64) bool,
    ) Error!u64 {
        var hb: [256]u8 = undefined;
        const pbuf = try c.gpa.alloc(u8, 32 + path.len);
        defer c.gpa.free(pbuf);
        var pw: ssh.W = .{ .b = pbuf };
        pw.str(path);
        pw.u32be(OpenFlags.write | OpenFlags.creat | OpenFlags.trunc);
        pw.u32be(A.permissions);
        pw.u32be(0o644);
        const h = try c.handleReply(try c.sendReq(T.open, pw.slice()), &hb);
        defer c.closeHandle(h) catch {};

        const buf = try c.gpa.alloc(u8, 300 + chunk);
        defer c.gpa.free(buf);
        var ids: [depth]u32 = undefined;
        var head: usize = 0;
        var inflight: usize = 0;
        var off: u64 = 0;
        var done = false;
        while (true) {
            while (!done and inflight < depth) {
                var w: ssh.W = .{ .b = buf };
                w.str(h);
                w.u64be(off);
                const len_at = w.n;
                w.u32be(0);
                var n: usize = 0;
                while (n < chunk) {
                    const k = source(ctx, buf[w.n + n .. w.n + chunk]) catch return error.ReadFailed;
                    if (k == 0) {
                        done = true;
                        break;
                    }
                    n += k;
                }
                if (n == 0) break;
                std.mem.writeInt(u32, buf[len_at..][0..4], @intCast(n), .big);
                w.n += n;
                ids[(head + inflight) % depth] = try c.sendReq(T.write, w.slice());
                inflight += 1;
                off += n;
            }
            if (inflight == 0) break;
            try c.expectStatusOk(ids[head]);
            head = (head + 1) % depth;
            inflight -= 1;
            if (!progress(ctx, off - @as(u64, inflight) * chunk)) return error.ReadFailed;
        }
        return off;
    }
};

/// sftp://user@host:port/path 拆开。user 和 port 可省（端口默认 22，路径默认 "."）。
pub const Url = struct {
    user: []const u8,
    host: []const u8,
    port: u16,
    path: []const u8,

    pub fn parse(s: []const u8) ?Url {
        const scheme = "sftp://";
        if (s.len < scheme.len or !std.ascii.eqlIgnoreCase(s[0..scheme.len], scheme)) return null;
        var rest = s[scheme.len..];
        const slash = std.mem.indexOfScalar(u8, rest, '/') orelse rest.len;
        const authority = rest[0..slash];
        rest = rest[slash..];
        var u: Url = .{ .user = "", .host = authority, .port = 22, .path = if (rest.len == 0) "/" else rest };
        if (std.mem.lastIndexOfScalar(u8, authority, '@')) |at| {
            u.user = authority[0..at];
            u.host = authority[at + 1 ..];
        }
        // [v6]:port 或 host:port
        if (u.host.len > 0 and u.host[0] == '[') {
            const close = std.mem.indexOfScalar(u8, u.host, ']') orelse return null;
            const after = u.host[close + 1 ..];
            if (after.len > 0) {
                if (after[0] != ':') return null;
                u.port = std.fmt.parseInt(u16, after[1..], 10) catch return null;
            }
            u.host = u.host[1..close];
        } else if (std.mem.indexOfScalar(u8, u.host, ':')) |colon| {
            u.port = std.fmt.parseInt(u16, u.host[colon + 1 ..], 10) catch return null;
            u.host = u.host[0..colon];
        }
        if (u.host.len == 0) return null;
        return u;
    }
};

test "Url.parse" {
    const u = Url.parse("sftp://bob@example.com:2222/home/bob").?;
    try std.testing.expectEqualStrings("bob", u.user);
    try std.testing.expectEqualStrings("example.com", u.host);
    try std.testing.expectEqual(@as(u16, 2222), u.port);
    try std.testing.expectEqualStrings("/home/bob", u.path);
    const v = Url.parse("SFTP://[::1]").?;
    try std.testing.expectEqualStrings("::1", v.host);
    try std.testing.expectEqual(@as(u16, 22), v.port);
    try std.testing.expectEqualStrings("/", v.path);
    try std.testing.expect(Url.parse("sftp://") == null);
    try std.testing.expect(Url.parse("http://x") == null);
}
