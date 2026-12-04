//! SFTP：在地址栏输入 `sftp://用户@主机:端口/路径`（用户、端口、路径都可省；省了路径就是登录后的主目录），
//! 像本地文件夹一样浏览服务器上的文件：
//!   * Enter / 双击文件夹进入，双击文件下载到临时文件夹后用关联程序打开；
//!   * Ctrl+C 把选中的文件 / 文件夹下载到临时文件夹，再放上剪贴板（之后可以粘贴到任何地方）；
//!   * Ctrl+V 把剪贴板里的本地文件 / 文件夹上传到当前文件夹（同名的先问替换还是跳过）；
//!   * Delete 永久删除（服务器上没有回收站，先确认），F2 重命名，Ctrl+Shift+N 新建文件夹，F5 刷新。
//! 协议在 core/ssh.zig、core/sftp.zig，连接（主机密钥确认、登录、复用）在 platform/win/sftpconn.zig。
//! 所有网络操作都在后台线程里做，做完发 WM_SFTP_DONE 回界面线程。

const std = @import("std");
const core = @import("core");
const sftp = core.sftp;
const i18n = core.i18n;
const win32 = @import("../platform/win/win32.zig");
const sftpconn = @import("../platform/win/sftpconn.zig");
const App = @import("App.zig");
const windows = std.os.windows;

const L = std.unicode.utf8ToUtf16LeStringLiteral;

pub const WM_SFTP_DONE = win32.WM_APP + 47;
pub const WM_SFTP_PROGRESS = win32.WM_APP + 48;

const scheme = L("sftp://");

pub fn isSftpPath(p: []const u16) bool {
    if (p.len < scheme.len) return false;
    for (p[0..scheme.len], scheme) |a, b| if (std.ascii.toLower(@truncate(a)) != b or a > 127) return false;
    return true;
}

pub fn active(self: *const App) bool {
    return isSftpPath(self.path.items);
}

/// 地址栏里输入的 sftp:// 地址整理一下：反斜杠换成斜杠，去掉末尾多余的斜杠（根 `/` 保留）。
pub fn normalize(buf: []u16, p: []const u16) []const u16 {
    const n = @min(p.len, buf.len);
    for (buf[0..n], p[0..n]) |*d, c| d.* = if (c == '\\') '/' else c;
    var s = buf[0..n];
    const auth_end = std.mem.indexOfScalarPos(u16, s, scheme.len, '/') orelse return s;
    while (s.len > auth_end + 1 and s[s.len - 1] == '/') s = s[0 .. s.len - 1];
    return s;
}

/// `sftp://u@h:p/a/b` 里 `/a/b` 开始的位置（没有路径时是长度）。
fn pathStart(p: []const u16) usize {
    return std.mem.indexOfScalarPos(u16, p, scheme.len, '/') orelse p.len;
}

/// 上一级：`/a/b` → `/a`，`/a` → `/`；已经在根上返回 null。
pub fn parent(p: []const u16) ?[]const u16 {
    const ps = pathStart(p);
    if (ps >= p.len or p.len == ps + 1) return null;
    const cut = std.mem.lastIndexOfScalar(u16, p, '/').?;
    return if (cut == ps) p[0 .. ps + 1] else p[0..cut];
}

/// 地址栏的分段：第一段是 `sftp://u@h:p`（点它去服务器根 `/`），后面每级一段。
pub fn crumbs(p: []const u16, out: *std.ArrayList(Crumb), gpa: std.mem.Allocator) void {
    const ps = pathStart(p);
    out.append(gpa, .{ .label_start = 0, .label_end = ps, .prefix_end = @min(ps + 1, p.len) }) catch return;
    var i = ps + 1;
    while (i < p.len) {
        const end = std.mem.indexOfScalarPos(u16, p, i, '/') orelse p.len;
        if (end > i) out.append(gpa, .{ .label_start = i, .label_end = end, .prefix_end = end }) catch return;
        i = end + 1;
    }
}
pub const Crumb = struct { label_start: usize, label_end: usize, prefix_end: usize };

/// 标签页、历史里显示的名字：最后一级（根显示主机名）。
pub fn title(p: []const u16) []const u16 {
    const ps = pathStart(p);
    if (ps + 1 < p.len) {
        const cut = std.mem.lastIndexOfScalar(u16, p, '/').?;
        return p[cut + 1 ..];
    }
    var host = p[scheme.len..ps];
    if (std.mem.lastIndexOfScalar(u16, host, '@')) |at| host = host[at + 1 ..];
    return host;
}

// ---------------------------------------------------------------- 后台任务

const Op = enum { list, open, copy_out, upload, delete, rename, mkdir };

const Pick = struct { name: []u8, dir: bool };

const Job = struct {
    gpa: std.mem.Allocator,
    arena: std.heap.ArenaAllocator,
    hwnd: win32.HWND,
    op: Op,
    gen: u32,
    /// 开始时的 App.path（结果回来时核对还在不在这个文件夹）
    path16: []u16,
    user: []u8,
    host: []u8,
    port: u16,
    /// 服务器上的文件夹（空 = 登录后的主目录）
    dir: []u8,
    picks: []Pick = &.{},
    /// rename 的新名字 / mkdir 的名字
    name2: []u8 = &.{},
    /// upload：本地的完整路径；skip 为 true 的不传（同名跳过）
    locals: [][]u16 = &.{},
    /// copy_out / open：下载到哪个本地文件夹
    temp: []u16 = &.{},
    // 结果
    err: ?anyerror = null,
    msg: [256]u8 = undefined,
    msg_len: usize = 0,
    /// list：解析出来的文件夹（主目录展开以后的绝对路径）
    resolved: []u8 = &.{},
    entries: []sftp.Entry = &.{},
    files: u32 = 0,
    bytes: u64 = 0,
    last_post: i64 = 0,
    ns: u64 = 0,
    t0: i64 = 0,

    fn run(j: *Job) void {
        j.work() catch |e| {
            j.err = e;
        };
        j.ns = App.nsSince(j.t0);
        if (!win32.PostMessageW(j.hwnd, WM_SFTP_DONE, 0, @bitCast(@intFromPtr(j))).toBool()) j.destroy();
    }

    fn destroy(j: *Job) void {
        j.arena.deinit();
        j.gpa.destroy(j);
    }

    fn a(j: *Job) std.mem.Allocator {
        return j.arena.allocator();
    }

    fn work(j: *Job) !void {
        const s = try sftpconn.acquire(j.gpa, j.user, j.host, j.port, j.hwnd);
        defer s.release();
        const cl = s.client();
        const dir = if (j.dir.len == 0) s.home else j.dir;
        j.opWork(cl, dir, s.home) catch |e| {
            // 连接层出错（断线、超时……）：这个连接作废，下次重连
            switch (e) {
                error.ConnectionClosed, error.ProtocolError, error.MacMismatch, error.Disconnected, error.PacketTooLarge, error.BadMessage => s.markDead(),
                else => {},
            }
            const m = cl.lastMessage();
            const n = @min(m.len, j.msg.len);
            @memcpy(j.msg[0..n], m[0..n]);
            j.msg_len = n;
            return e;
        };
    }

    fn opWork(j: *Job, cl: *sftp.Client, dir: []const u8, home: []const u8) !void {
        _ = home;
        switch (j.op) {
            .list => {
                j.resolved = try j.a().dupe(u8, dir);
                const ents = try cl.list(j.a(), dir);
                // 符号链接：看它指向的是不是文件夹（和 ls -L 一样）
                for (ents) |*e| if (e.attrs.isLink()) {
                    const full = try join(j.a(), dir, e.name);
                    if (cl.stat(full)) |t| {
                        e.attrs.perms = t.perms;
                        e.attrs.size = t.size;
                    } else |_| {}
                };
                j.entries = ents;
            },
            .open, .copy_out => for (j.picks) |p| {
                const remote = try join(j.a(), dir, p.name);
                const local = try joinLocal(j.a(), j.temp, p.name);
                if (p.dir) try j.downloadDir(cl, remote, local) else try j.downloadFile(cl, remote, local, null);
            },
            .upload => for (j.locals) |l| {
                const name = std.fs.path.basenameWindows(l8: {
                    break :l8 try std.unicode.utf16LeToUtf8Alloc(j.a(), l);
                });
                const remote = try join(j.a(), dir, name);
                try j.upload(cl, l, remote);
            },
            .delete => for (j.picks) |p| {
                const remote = try join(j.a(), dir, p.name);
                if (p.dir) try j.removeTree(cl, remote) else try cl.remove(remote);
                j.files += 1;
            },
            .rename => try cl.rename(try join(j.a(), dir, j.picks[0].name), try join(j.a(), dir, j.name2)),
            .mkdir => try cl.mkdir(try join(j.a(), dir, j.name2)),
        }
    }

    fn progress(j: *Job) void {
        const now = App.qpc();
        // 大约每 0.2 秒报一次（QPC 频率至少 1 MHz，粗略按 10 MHz 算也只是报得慢点）
        if (now - j.last_post < 2_000_000) return;
        j.last_post = now;
        _ = win32.PostMessageW(j.hwnd, WM_SFTP_PROGRESS, @intCast(j.bytes), @backingInt(j.op));
    }

    // ---- 下载

    const LocalFile = struct {
        h: windows.HANDLE,
        j: *Job,
        fn write(f: *LocalFile, d: []const u8) anyerror!void {
            var n: u32 = 0;
            if (!win32.WriteFile(f.h, d.ptr, @intCast(d.len), &n, null).toBool() or n != d.len) return error.WriteFailed;
            f.j.bytes += d.len;
            f.j.progress();
        }
        fn prog(_: *LocalFile, _: u64) bool {
            return true;
        }
        fn read(f: *LocalFile, b: []u8) anyerror!usize {
            var n: u32 = 0;
            if (!win32.ReadFile(f.h, b.ptr, @intCast(@min(b.len, 1 << 20)), &n, null).toBool()) return error.ReadFailed;
            f.j.bytes += n;
            f.j.progress();
            return n;
        }
    };

    fn downloadFile(j: *Job, cl: *sftp.Client, remote: []const u8, local: [:0]const u16, mtime: ?u32) !void {
        const h = win32.CreateFileW(local, win32.GENERIC_WRITE, 0, null, win32.CREATE_ALWAYS, win32.FILE_ATTRIBUTE_NORMAL, null);
        if (h == win32.INVALID_HANDLE_VALUE) return error.CannotCreateLocalFile;
        defer windows.CloseHandle(h);
        var f: LocalFile = .{ .h = h, .j = j };
        _ = try cl.download(remote, &f, LocalFile.write, LocalFile.prog);
        // 保留服务器上的修改时间
        const mt = mtime orelse (cl.stat(remote) catch sftp.Attrs{}).mtime;
        if (mt) |t| {
            const ft: windows.FILETIME = fileTime(t);
            _ = SetFileTime(h, null, null, &ft);
        }
        j.files += 1;
    }

    fn downloadDir(j: *Job, cl: *sftp.Client, remote: []const u8, local: [:0]const u16) !void {
        _ = win32.CreateDirectoryW(local, null);
        const ents = try cl.list(j.a(), remote);
        for (ents) |e| {
            const r = try join(j.a(), remote, e.name);
            const l = try joinLocal(j.a(), local, e.name);
            var attrs = e.attrs;
            if (attrs.isLink()) attrs = cl.stat(r) catch continue;
            if (attrs.isDir()) try j.downloadDir(cl, r, l) else try j.downloadFile(cl, r, l, attrs.mtime);
        }
    }

    // ---- 上传

    fn upload(j: *Job, cl: *sftp.Client, local: []const u16, remote: []const u8) !void {
        const lz = try j.a().dupeSentinel(u16, local, 0);
        var fd: win32.WIN32_FIND_DATAW = undefined;
        const fh = win32.FindFirstFileW(lz, &fd);
        if (fh == win32.INVALID_HANDLE_VALUE) return error.FileNotFound;
        _ = win32.FindClose(fh);
        if (fd.dwFileAttributes & win32.FILE_ATTRIBUTE_DIRECTORY != 0) {
            cl.mkdir(remote) catch |e| if (!(cl.stat(remote) catch sftp.Attrs{}).isDir()) return e;
            const pat = try std.mem.concatWithSentinel(j.a(), u16, &.{ local, L("\\*") }, 0);
            var d: win32.WIN32_FIND_DATAW = undefined;
            const h = win32.FindFirstFileW(pat, &d);
            if (h == win32.INVALID_HANDLE_VALUE) return;
            defer _ = win32.FindClose(h);
            while (true) {
                const nm = std.mem.sliceTo(&d.cFileName, 0);
                if (!std.mem.eql(u16, nm, L(".")) and !std.mem.eql(u16, nm, L(".."))) {
                    const sub = try joinLocal(j.a(), local, try std.unicode.utf16LeToUtf8Alloc(j.a(), nm));
                    const r = try join(j.a(), remote, try std.unicode.utf16LeToUtf8Alloc(j.a(), nm));
                    try j.upload(cl, sub, r);
                }
                if (!win32.FindNextFileW(h, &d).toBool()) break;
            }
            return;
        }
        const h = win32.CreateFileW(lz, win32.GENERIC_READ, win32.FILE_SHARE_ALL, null, win32.OPEN_EXISTING, 0, null);
        if (h == win32.INVALID_HANDLE_VALUE) return error.CannotOpenLocalFile;
        defer windows.CloseHandle(h);
        var f: LocalFile = .{ .h = h, .j = j };
        _ = try cl.upload(remote, &f, LocalFile.read, LocalFile.prog);
        const ft = fd.ftLastWriteTime;
        const t100: u64 = (@as(u64, ft.dwHighDateTime) << 32) | ft.dwLowDateTime;
        const unix = @as(i64, @intCast(t100 / 10_000_000)) - 11644473600;
        if (unix > 0 and unix < std.math.maxInt(u32)) cl.setMtime(remote, @intCast(unix)) catch {};
        j.files += 1;
    }

    fn removeTree(j: *Job, cl: *sftp.Client, remote: []const u8) !void {
        const ents = try cl.list(j.a(), remote);
        for (ents) |e| {
            const r = try join(j.a(), remote, e.name);
            // 符号链接只删链接本身，不进去
            if (e.attrs.isDir() and !e.attrs.isLink()) try j.removeTree(cl, r) else try cl.remove(r);
        }
        try cl.rmdir(remote);
    }
};

extern "kernel32" fn SetFileTime(windows.HANDLE, ?*const windows.FILETIME, ?*const windows.FILETIME, ?*const windows.FILETIME) callconv(.winapi) win32.BOOL;

fn fileTime(unix: u32) windows.FILETIME {
    const t: u64 = (@as(u64, unix) + 11644473600) * 10_000_000;
    return .{ .dwLowDateTime = @truncate(t), .dwHighDateTime = @truncate(t >> 32) };
}

fn join(a: std.mem.Allocator, dir: []const u8, name: []const u8) ![]u8 {
    if (dir.len > 0 and dir[dir.len - 1] == '/') return std.mem.concat(a, u8, &.{ dir, name });
    return std.mem.concat(a, u8, &.{ dir, "/", name });
}

/// 本地路径拼上服务器上的名字。Windows 文件名里不能有的字符（服务器上可以有）换成下划线。
fn joinLocal(a: std.mem.Allocator, dir: []const u16, name8: []const u8) ![:0]u16 {
    const name = try std.unicode.utf8ToUtf16LeAlloc(a, name8);
    for (name) |*c| if (c.* < 32 or std.mem.indexOfScalar(u16, L("\\/:*?\"<>|"), c.*) != null) {
        c.* = '_';
    };
    return std.mem.concatWithSentinel(a, u16, &.{ dir, L("\\"), name }, 0);
}

fn newJob(self: *App, op: Op) !*Job {
    const url8 = try std.unicode.utf16LeToUtf8Alloc(self.gpa, self.path.items);
    defer self.gpa.free(url8);
    const u = sftp.Url.parse(url8) orelse return error.BadSftpAddress;
    const j = try self.gpa.create(Job);
    j.* = .{
        .gpa = self.gpa,
        .arena = .init(self.gpa),
        .hwnd = self.hwnd,
        .op = op,
        .gen = gen,
        .path16 = &.{},
        .user = &.{},
        .host = &.{},
        .port = u.port,
        .dir = &.{},
        .t0 = App.qpc(),
    };
    errdefer j.destroy();
    const ar = j.a();
    j.path16 = try ar.dupe(u16, self.path.items);
    j.user = try percentDecode(ar, u.user);
    j.host = try ar.dupe(u8, u.host);
    // sftp://host（没有路径）= 主目录
    j.dir = if (pathStart(self.path.items) >= self.path.items.len) &.{} else try percentDecode(ar, u.path);
    return j;
}

/// 地址里的 %xx（用户名里的 @ 写成 %40 这种）。
fn percentDecode(a: std.mem.Allocator, s: []const u8) ![]u8 {
    var out = try a.alloc(u8, s.len);
    var n: usize = 0;
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        if (s[i] == '%' and i + 2 < s.len) {
            if (std.fmt.parseInt(u8, s[i + 1 .. i + 3], 16)) |b| {
                out[n] = b;
                n += 1;
                i += 2;
                continue;
            } else |_| {}
        }
        out[n] = s[i];
        n += 1;
    }
    out = out[0..n];
    return out;
}

/// 每次换文件夹 / 重列加一：回来的结果对不上就丢掉
var gen: u32 = 0;
/// 正在跑的传输（下载、上传）个数，进度消息只在有传输时显示
var transfers: u32 = 0;

fn start(self: *App, j: *Job) void {
    const t = std.Thread.spawn(.{ .stack_size = 1024 * 1024 }, Job.run, .{j}) catch {
        j.destroy();
        return self.setNotice("起不了后台线程", .{}, true);
    };
    t.detach();
}

/// 列当前文件夹。
pub fn load(self: *App, silent: bool) !void {
    gen +%= 1;
    const j = newJob(self, .list) catch |e| {
        self.status = .{ .failed = error.Unexpected };
        if (e == error.BadSftpAddress) self.setNotice("SFTP 地址写法：sftp://用户名@主机:端口/路径（用户名、端口、路径可以不写）", .{}, true);
        self.list.deinit(self.gpa);
        self.list = .{};
        try self.resetSelection();
        self.invalidate();
        return;
    };
    if (!silent) {
        self.list.deinit(self.gpa);
        self.list = .{};
        try self.resetSelection();
    }
    self.status = .loading;
    self.invalidate();
    start(self, j);
}

pub fn onDone(self: *App, lp: win32.LPARAM) void {
    const j: *Job = @ptrFromInt(@as(usize, @bitCast(lp)));
    defer j.destroy();
    if (j.op != .list) {
        if (j.op == .open or j.op == .copy_out or j.op == .upload) transfers -|= 1;
        return finishOp(self, j);
    }
    if (j.gen != gen) return;
    if (current(self, j)) return applyList(self, j);
    const split_mod = @import("split.zig");
    if (split_mod.isOn(self)) {
        const sv = split_mod.enter(self);
        defer split_mod.leave(self, sv);
        if (current(self, j)) applyList(self, j);
    }
}

fn current(self: *const App, j: *const Job) bool {
    return active(self) and std.mem.eql(u16, self.path.items, j.path16);
}

fn failText(self: *App, j: *const Job, w: []const u8) void {
    const e = j.err.?;
    const m = j.msg[0..j.msg_len];
    switch (e) {
        error.Cancelled => self.setNotice("已取消登录", .{}, false),
        error.HostKeyDeclined => self.setNotice("没有连接：没有确认服务器的密钥", .{}, true),
        error.HostKeyChanged => self.setNotice("拒绝连接：{s} 的主机密钥和以前记下的不一样（服务器重装过，或者有人冒充）。确认没问题后从 known_hosts 里删掉旧记录再连", .{j.host}, true),
        error.AuthFailed => self.setNotice("登录 {s} 失败：用户名或密码不对，或者服务器不接受这种登录方式", .{j.host}, true),
        error.HostNotFound => self.setNotice("找不到主机 {s}", .{j.host}, true),
        error.ConnectionRefused => self.setNotice("连不上 {s} 的 {d} 端口（服务器没开 SSH，或者被防火墙挡了）", .{ j.host, j.port }, true),
        error.NoCommonAlgorithm => self.setNotice("{s} 的 SSH 加密方式太旧，zfe 不支持（需要 curve25519 密钥交换和 AES-CTR / ChaCha20 加密）", .{j.host}, true),
        error.NoSuchFile => self.setNotice("{s}失败：服务器上没有这个文件或文件夹", .{w}, true),
        error.PermissionDenied => self.setNotice("{s}失败：服务器拒绝了（没有权限）", .{w}, true),
        error.ConnectionClosed, error.Disconnected => self.setNotice("{s}失败：和 {s} 的连接断了，再试一次会重新连接", .{ w, j.host }, true),
        else => if (m.len > 0)
            self.setNotice("{s}失败（{t}：{s}）", .{ w, e, m }, true)
        else
            self.setNotice("{s}失败（{t}）", .{ w, e }, true),
    }
}

fn applyList(self: *App, j: *Job) void {
    if (j.err != null) {
        self.status = .{ .failed = error.Unexpected };
        self.list.deinit(self.gpa);
        self.list = .{};
        self.resetSelection() catch {};
        failText(self, j, i18n.t("列出文件夹"));
        self.invalidate();
        return;
    }
    // sftp://host → sftp://host/home/user：地址栏写成实际的文件夹
    if (pathStart(self.path.items) >= self.path.items.len and j.resolved.len > 0) {
        const r16 = std.unicode.utf8ToUtf16LeAlloc(self.gpa, j.resolved) catch return;
        defer self.gpa.free(r16);
        self.path.appendSlice(self.gpa, r16) catch return;
        self.updateTitle();
        @import("address.zig").rebuild(self);
    }
    self.list.deinit(self.gpa);
    self.list = .{};
    for (j.entries) |e| {
        const name = std.unicode.utf8ToUtf16LeAlloc(self.gpa, e.name) catch continue;
        defer self.gpa.free(name);
        const mt: i64 = if (e.attrs.mtime) |t| @bitCast((@as(u64, t) + 11644473600) * 10_000_000) else 0;
        self.list.append(self.gpa, name, .{
            .attrs = .{ .DIRECTORY = e.attrs.isDir(), .HIDDEN = e.name.len > 0 and e.name[0] == '.' },
            .size = if (e.attrs.isDir()) 0 else e.attrs.size orelse 0,
            .mtime = mt,
        }) catch |er| return self.report(er);
    }
    self.sortList() catch |er| return self.report(er);
    self.status = .{ .ok = .{ .elapsed_ns = j.ns } };
    self.resetSelection() catch {};
    self.applyAfterLoad();
    self.invalidate();
}

fn finishOp(self: *App, j: *Job) void {
    if (j.err != null) {
        failText(self, j, switch (j.op) {
            .open => i18n.t("打开"),
            .copy_out => i18n.t("下载"),
            .upload => i18n.t("上传"),
            .delete => i18n.t("删除"),
            .rename => i18n.t("重命名"),
            .mkdir => i18n.t("新建文件夹"),
            .list => unreachable,
        });
        if (j.op != .open and j.op != .copy_out and current(self, j)) self.reloadSilent();
        return;
    }
    switch (j.op) {
        .open => {
            const p = joinLocal(j.a(), j.temp, j.picks[0].name) catch return;
            self.setNotice("", .{}, false);
            _ = win32.ShellExecuteW(self.hwnd, null, p, null, null, win32.SW_SHOWNORMAL);
        },
        .copy_out => {
            var paths: std.ArrayList(u16) = .empty;
            defer paths.deinit(self.gpa);
            for (j.picks) |p| {
                const l = joinLocal(j.a(), j.temp, p.name) catch return;
                paths.appendSlice(self.gpa, l[0 .. l.len + 1]) catch return;
            }
            paths.append(self.gpa, 0) catch return;
            if (!setClipboardFiles(self, paths.items)) return self.setNotice("剪贴板被别的程序占用，没能复制", .{}, true);
            self.setNotice("已下载 {d} 个文件（{d} 字节），可以粘贴了", .{ j.files, j.bytes }, false);
        },
        .upload => {
            self.setNotice("已上传 {d} 个文件（{d} 字节）", .{ j.files, j.bytes }, false);
            if (current(self, j)) self.reloadSilent();
        },
        .delete, .mkdir, .rename => if (current(self, j)) {
            if (j.op == .mkdir) {
                const n16 = std.unicode.utf8ToUtf16LeAlloc(self.gpa, j.name2) catch return self.reloadSilent();
                defer self.gpa.free(n16);
                self.keepOnly(n16, true);
            } else if (j.op == .rename) {
                const n16 = std.unicode.utf8ToUtf16LeAlloc(self.gpa, j.name2) catch return self.reloadSilent();
                defer self.gpa.free(n16);
                self.keepOnly(n16, false);
            }
            self.reloadSilent();
        },
        .list => unreachable,
    }
}

pub fn onProgress(self: *App, wp: win32.WPARAM, lp: win32.LPARAM) void {
    if (transfers == 0) return;
    const op: Op = @fromBackingInt(@intCast(@as(u8, @intCast(lp))));
    var b: [32]u8 = undefined;
    const size = std.fmt.bufPrint(&b, "{Bi:.1}", .{@as(u64, wp)}) catch "";
    switch (op) {
        .upload => self.setNotice("正在上传… {s}", .{size}, false),
        else => self.setNotice("正在下载… {s}", .{size}, false),
    }
}

// ---------------------------------------------------------------- 操作

fn picks(self: *App, j: *Job, only: ?u32) !void {
    var out: std.ArrayList(Pick) = .empty;
    const attrs = self.list.items.items(.attrs);
    if (only) |idx| {
        try out.append(j.a(), .{ .name = try std.unicode.utf16LeToUtf8Alloc(j.a(), self.list.name(idx)), .dir = attrs[idx].DIRECTORY });
    } else {
        var it = self.selected.iterator(.{});
        while (it.next()) |i| try out.append(j.a(), .{ .name = try std.unicode.utf16LeToUtf8Alloc(j.a(), self.list.name(@intCast(i))), .dir = attrs[i].DIRECTORY });
    }
    j.picks = out.items;
}

/// 下载用的临时文件夹：%TEMP%\zfe-sftp\<随机>
fn tempDir(self: *App, j: *Job) !void {
    _ = self;
    var tmp: [261]u16 = undefined;
    const tn = win32.GetTempPathW(@intCast(tmp.len), &tmp);
    if (tn == 0 or tn > 200) return error.NoTempDir;
    var hb: [40]u8 = undefined;
    const tag = std.fmt.bufPrint(&hb, "zfe-sftp\\{x}", .{@as(u64, @bitCast(App.qpc()))}) catch unreachable;
    const t16 = try std.unicode.utf8ToUtf16LeAlloc(j.a(), tag);
    const base = try std.mem.concatWithSentinel(j.a(), u16, &.{ tmp[0..tn], L("zfe-sftp") }, 0);
    _ = win32.CreateDirectoryW(base, null);
    const d = try std.mem.concatWithSentinel(j.a(), u16, &.{ tmp[0..tn], t16 }, 0);
    _ = win32.CreateDirectoryW(d, null);
    j.temp = d;
}

/// Enter / 双击：文件夹进去，文件下载到临时文件夹再打开。
pub fn open(self: *App, idx: u32) void {
    const name = self.list.name(idx);
    if (self.list.items.items(.attrs)[idx].DIRECTORY) {
        const full = childPath(self, name) catch return;
        defer self.gpa.free(full);
        return self.navigate(full, .push) catch |e| self.report(e);
    }
    const j = newJob(self, .open) catch |e| return self.report(e);
    picks(self, j, idx) catch |e| {
        j.destroy();
        return self.report(e);
    };
    tempDir(self, j) catch |e| {
        j.destroy();
        return self.report(e);
    };
    transfers += 1;
    self.setNotice("正在下载“{f}”…", .{std.unicode.fmtUtf16Le(name)}, false);
    start(self, j);
}

pub fn childPath(self: *App, name: []const u16) ![]u16 {
    const p = self.path.items;
    const sep: []const u16 = if (pathStart(p) >= p.len) L("/") else if (p[p.len - 1] == '/') L("") else L("/");
    return std.mem.concat(self.gpa, u16, &.{ p, sep, name });
}

/// Ctrl+C：选中的下载到临时文件夹，再把这些本地文件放上剪贴板。
pub fn copyOut(self: *App) void {
    if (self.selected.count() == 0) return;
    const j = newJob(self, .copy_out) catch |e| return self.report(e);
    picks(self, j, null) catch |e| {
        j.destroy();
        return self.report(e);
    };
    tempDir(self, j) catch |e| {
        j.destroy();
        return self.report(e);
    };
    transfers += 1;
    self.setNotice("正在下载 {d} 个项目…", .{j.picks.len}, false);
    start(self, j);
}

fn setClipboardFiles(self: *App, list: []const u16) bool {
    // DROPFILES（shlobj.h）：pFiles、pt、fNC、fWide，后面跟以双 0 结尾的路径列表
    const hdr = 20;
    const mem = win32.GlobalAlloc(win32.GMEM_MOVEABLE, hdr + list.len * 2) orelse return false;
    const p: [*]u8 = @ptrCast(win32.GlobalLock(mem) orelse {
        _ = win32.GlobalFree(mem);
        return false;
    });
    @memset(p[0..hdr], 0);
    std.mem.writeInt(u32, p[0..4], hdr, .little);
    std.mem.writeInt(u32, p[16..20], 1, .little);
    @memcpy(p[hdr..][0 .. list.len * 2], std.mem.sliceAsBytes(list));
    _ = win32.GlobalUnlock(mem);
    if (!win32.OpenClipboard(self.hwnd).toBool()) {
        _ = win32.GlobalFree(mem);
        return false;
    }
    _ = win32.EmptyClipboard();
    if (win32.SetClipboardData(win32.CF_HDROP, mem) == null) _ = win32.GlobalFree(mem);
    _ = win32.CloseClipboard();
    return true;
}

/// Ctrl+V：剪贴板里的本地文件 / 文件夹上传到这里。
pub fn paste(self: *App) void {
    const j = newJob(self, .upload) catch |e| return self.report(e);
    var ok = false;
    defer if (!ok) j.destroy();
    var locals: std.ArrayList([]u16) = .empty;
    {
        if (!win32.OpenClipboard(self.hwnd).toBool()) return self.setNotice("剪贴板被别的程序占用", .{}, true);
        defer _ = win32.CloseClipboard();
        const hdrop = win32.GetClipboardData(win32.CF_HDROP) orelse return self.setNotice("剪贴板里没有文件", .{}, false);
        const count = win32.DragQueryFileW(hdrop, 0xFFFFFFFF, null, 0);
        var buf: [core.path.max_len + 1]u16 = undefined;
        for (0..count) |i| {
            const n = win32.DragQueryFileW(hdrop, @intCast(i), &buf, buf.len);
            if (n == 0 or n >= buf.len) continue;
            locals.append(j.a(), j.a().dupe(u16, buf[0..n]) catch return) catch return;
        }
    }
    if (locals.items.len == 0) return;
    // 同名的先问
    var clash: usize = 0;
    for (locals.items) |l| {
        const base = l[(std.mem.lastIndexOfScalar(u16, l, '\\') orelse return) + 1 ..];
        for (0..self.list.len()) |i| if (App.eqlIgnoreCase(self.list.name(@intCast(i)), base)) {
            clash += 1;
            break;
        };
    }
    if (clash > 0) {
        var mb: [300]u8 = undefined;
        const msg = i18n.bufPrint(&mb, "服务器上已经有 {d} 个同名的项目。\n\n是：替换它们\n否：跳过同名的，只传其余的", .{clash}) catch return;
        var wb: [320]u16 = undefined;
        const wn = std.unicode.utf8ToUtf16Le(wb[0 .. wb.len - 1], msg) catch return;
        wb[wn] = 0;
        const r = win32.MessageBoxW(self.hwnd, wb[0..wn :0], i18n.T("上传"), win32.MB_YESNOCANCEL | win32.MB_ICONWARNING);
        if (r == win32.IDCANCEL) return;
        if (r != win32.IDYES) {
            var keep: usize = 0;
            for (locals.items) |l| {
                const base = l[std.mem.lastIndexOfScalar(u16, l, '\\').? + 1 ..];
                var dup = false;
                for (0..self.list.len()) |i| if (App.eqlIgnoreCase(self.list.name(@intCast(i)), base)) {
                    dup = true;
                };
                if (!dup) {
                    locals.items[keep] = l;
                    keep += 1;
                }
            }
            locals.items.len = keep;
            if (keep == 0) return self.setNotice("同名的都跳过了，没有要上传的", .{}, false);
        }
    }
    j.locals = locals.items;
    ok = true;
    transfers += 1;
    self.setNotice("正在上传 {d} 个项目…", .{j.locals.len}, false);
    start(self, j);
}

/// Delete / Shift+Delete：服务器上没有回收站，确认后永久删除。
pub fn delete(self: *App) void {
    const n = self.selected.count();
    if (n == 0) return;
    var mb: [600]u8 = undefined;
    const msg = if (n == 1) blk: {
        var it = self.selected.iterator(.{});
        const i = it.next().?;
        break :blk i18n.bufPrint(&mb, "要永久删除服务器上的“{f}”吗？\n\n服务器上没有回收站，删了就找不回来。", .{std.unicode.fmtUtf16Le(self.list.name(@intCast(i)))}) catch return;
    } else i18n.bufPrint(&mb, "要永久删除服务器上的这 {d} 个项目吗？\n\n服务器上没有回收站，删了就找不回来。", .{n}) catch return;
    var wb: [620]u16 = undefined;
    const wn = std.unicode.utf8ToUtf16Le(wb[0 .. wb.len - 1], msg) catch return;
    wb[wn] = 0;
    if (win32.MessageBoxW(self.hwnd, wb[0..wn :0], i18n.T("删除"), win32.MB_YESNO | win32.MB_ICONWARNING | win32.MB_DEFBUTTON2) != win32.IDYES) return;
    const j = newJob(self, .delete) catch |e| return self.report(e);
    picks(self, j, null) catch |e| {
        j.destroy();
        return self.report(e);
    };
    start(self, j);
}

pub fn rename(self: *App, old: []const u16, new: []const u16) void {
    const j = newJob(self, .rename) catch |e| return self.report(e);
    var ps = j.a().alloc(Pick, 1) catch return j.destroy();
    ps[0] = .{ .name = std.unicode.utf16LeToUtf8Alloc(j.a(), old) catch return j.destroy(), .dir = false };
    j.picks = ps;
    j.name2 = std.unicode.utf16LeToUtf8Alloc(j.a(), new) catch return j.destroy();
    start(self, j);
}

/// Ctrl+Shift+N：起一个还没用过的名字建文件夹，建好后进入重命名。
pub fn newFolder(self: *App) void {
    const base = i18n.t("新建文件夹");
    var nb: [80]u8 = undefined;
    var name: []const u8 = base;
    var n: u32 = 2;
    while (exists(self, name) and n < 1000) : (n += 1) name = std.fmt.bufPrint(&nb, "{s} ({d})", .{ base, n }) catch break;
    const j = newJob(self, .mkdir) catch |e| return self.report(e);
    j.name2 = j.a().dupe(u8, name) catch return j.destroy();
    start(self, j);
}

fn exists(self: *const App, name8: []const u8) bool {
    var b: [128]u16 = undefined;
    const k = std.unicode.utf8ToUtf16Le(&b, name8) catch return false;
    for (0..self.list.len()) |i| if (App.eqlIgnoreCase(self.list.name(@intCast(i)), b[0..k])) return true;
    return false;
}

test isSftpPath {
    try std.testing.expect(isSftpPath(L("sftp://h")));
    try std.testing.expect(isSftpPath(L("SFTP://u@h:22/x")));
    try std.testing.expect(!isSftpPath(L("C:\\sftp")));
    try std.testing.expect(!isSftpPath(L("sftp:/")));
}

test parent {
    try std.testing.expectEqualSlices(u16, L("sftp://h/a"), parent(L("sftp://h/a/b")).?);
    try std.testing.expectEqualSlices(u16, L("sftp://h/"), parent(L("sftp://h/a")).?);
    try std.testing.expect(parent(L("sftp://h/")) == null);
    try std.testing.expect(parent(L("sftp://h")) == null);
}

test title {
    try std.testing.expectEqualSlices(u16, L("b"), title(L("sftp://u@h:2/a/b")));
    try std.testing.expectEqualSlices(u16, L("h:2"), title(L("sftp://u@h:2/")));
}

test normalize {
    var b: [64]u16 = undefined;
    try std.testing.expectEqualSlices(u16, L("sftp://h/a/b"), normalize(&b, L("sftp://h\\a\\b\\")));
    try std.testing.expectEqualSlices(u16, L("sftp://h/"), normalize(&b, L("sftp://h//")));
    try std.testing.expectEqualSlices(u16, L("sftp://h"), normalize(&b, L("sftp://h")));
}

test "percentDecode" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectEqualStrings("a@b c", try percentDecode(arena.allocator(), "a%40b%20c"));
    try std.testing.expectEqualStrings("100%", try percentDecode(arena.allocator(), "100%"));
}
