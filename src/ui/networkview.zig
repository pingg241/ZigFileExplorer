//! “网络”视图：局域网里找到的计算机和设备（platform/win/netdiscover.zig 在后台线程发 WS-Discovery、
//! SSDP M-SEARCH 和 NetBIOS 节点状态查询）。
//! 每台计算机是一个文件夹，打开就是 `\\名字`（netview.zig 列出它的共享）；
//! UPnP 设备（路由器、媒体设备、打印机……）是一项，“类型”列是它的类别，打开是它的设备网页
//! （资源管理器里的“查看设备网页”），没有网页就提示一下。
//! 找的过程要等对方回复（最多 2 秒），所以在后台做，完了发 WM_NETWORK_DONE。

const std = @import("std");
const core = @import("core");
const i18n = core.i18n;
const win32 = @import("../platform/win/win32.zig");
const netdiscover = @import("../platform/win/netdiscover.zig");
const split_mod = @import("split.zig");
const App = @import("App.zig");

const L = std.unicode.utf8ToUtf16LeStringLiteral;

pub const WM_NETWORK_DONE = win32.WM_APP + 30;
/// 等回复的时间：WS-Discovery 规定设备在 0～500 ms 的随机延迟后回复（APP_MAX_DELAY），留足余量
pub const wait_ms = 2000;

/// 在 `App.path` 里的写法（不是合法的文件系统路径）。
pub const path = L("网络");

pub const Kind = enum {
    computer,
    media,
    infrastructure,
    printer,
    other,

    pub fn label(k: Kind) []const u16 {
        return switch (k) {
            .computer => i18n.T("计算机"),
            .media => i18n.T("媒体设备"),
            .infrastructure => i18n.T("网络基础设施"),
            .printer => i18n.T("打印机"),
            .other => i18n.T("其他设备"),
        };
    }
};

/// 列表里每一项的附加信息（按名字对应；App.net_info 持有）。
pub const Info = struct {
    name: []u16,
    kind: Kind,
    /// 设备网页（http/https），可能为空
    url: []u16,

    pub fn deinit(i: Info, gpa: std.mem.Allocator) void {
        gpa.free(i.name);
        gpa.free(i.url);
    }
};

pub fn clearInfo(self: *App) void {
    for (self.net_info.items) |i| i.deinit(self.gpa);
    self.net_info.clearRetainingCapacity();
}

fn infoOf(self: *const App, idx: u32) ?*const Info {
    if (!active(self)) return null;
    const n = self.list.name(idx);
    for (self.net_info.items) |*i| if (std.mem.eql(u16, i.name, n)) return i;
    return null;
}

/// 第 `idx` 项的类别（分组用）；对不上的算“其他设备”。
pub fn kindOf(self: *const App, idx: u32) Kind {
    return if (infoOf(self, idx)) |i| i.kind else .other;
}

/// “类型”列：计算机 / 媒体设备 / 网络基础设施 / 打印机 / 其他设备。
pub fn typeText(self: *const App, idx: u32) ?[]const u16 {
    const i = infoOf(self, idx) orelse return null;
    return i.kind.label();
}

pub fn isNetworkPath(p: []const u16) bool {
    return std.mem.eql(u16, p, path) or App.eqlIgnoreCase(p, L("shell:NetworkPlacesFolder"));
}

pub fn active(self: *const App) bool {
    return std.mem.eql(u16, self.path.items, path);
}

const Job = struct {
    gpa: std.mem.Allocator,
    hwnd: win32.HWND,
    arena: std.heap.ArenaAllocator,
    result: netdiscover.Result = .{},
    failed: bool = false,
    ns: u64 = 0,

    fn run(j: *Job) void {
        const t0 = App.qpc();
        j.result = netdiscover.discover(j.arena.allocator(), wait_ms) catch blk: {
            j.failed = true;
            break :blk .{};
        };
        j.ns = App.nsSince(t0);
        if (!win32.PostMessageW(j.hwnd, WM_NETWORK_DONE, 0, @bitCast(@intFromPtr(j))).toBool()) j.destroy();
    }

    fn destroy(j: *Job) void {
        var a = j.arena;
        a.deinit();
        j.gpa.destroy(j);
    }
};

pub fn load(self: *App) !void {
    clearInfo(self);
    self.list.deinit(self.gpa);
    self.list = .{ .show_all = true };
    self.status = .loading;
    try self.resetSelection();
    self.invalidate();
    const j = try self.gpa.create(Job);
    j.* = .{ .gpa = self.gpa, .hwnd = self.hwnd, .arena = .init(self.gpa) };
    const t = std.Thread.spawn(.{ .stack_size = 512 * 1024 }, Job.run, .{j}) catch |e| {
        j.destroy();
        return e;
    };
    t.detach();
}

pub fn onDone(self: *App, lp: win32.LPARAM) void {
    const j: *Job = @ptrFromInt(@as(usize, @bitCast(lp)));
    defer j.destroy();
    if (waiting(self)) return apply(self, j);
    if (split_mod.isOn(self)) {
        const sv = split_mod.enter(self);
        defer split_mod.leave(self, sv);
        if (waiting(self)) apply(self, j);
    }
}

fn waiting(self: *const App) bool {
    return self.status == .loading and active(self);
}

fn apply(self: *App, j: *Job) void {
    if (j.failed) {
        self.status = .idle;
        self.setNotice("无法在网络上查找计算机（网络不可用）", .{}, true);
        self.invalidate();
        return;
    }
    clearInfo(self);
    for (j.result.computers.items) |c| {
        addInfo(self, c.name, .computer, &.{}) catch |e| return self.report(e);
        self.list.append(self.gpa, c.name, .{ .attrs = .{ .DIRECTORY = true }, .size = 0, .mtime = 0 }) catch |e| return self.report(e);
    }
    for (j.result.devices.items) |d| {
        // 同名的设备（两台一样的路由器）后面加 IP 区分
        var nbuf: [300]u16 = undefined;
        var name: []const u16 = d.name;
        for (self.net_info.items) |i| if (std.mem.eql(u16, i.name, d.name)) {
            const n = @min(d.name.len, nbuf.len - d.ip.len - 3);
            @memcpy(nbuf[0..n], d.name[0..n]);
            nbuf[n] = ' ';
            nbuf[n + 1] = '(';
            @memcpy(nbuf[n + 2 ..][0..d.ip.len], d.ip);
            nbuf[n + 2 + d.ip.len] = ')';
            name = nbuf[0 .. n + 3 + d.ip.len];
            break;
        };
        const kind: Kind = switch (d.category) {
            .media => .media,
            .infrastructure => .infrastructure,
            .printer => .printer,
            .other => .other,
        };
        addInfo(self, name, kind, d.url) catch |e| return self.report(e);
        self.list.append(self.gpa, name, .{ .attrs = .{}, .size = 0, .mtime = 0 }) catch |e| return self.report(e);
    }
    self.sortList() catch |e| return self.report(e);
    self.status = .{ .ok = .{ .elapsed_ns = j.ns } };
    self.resetSelection() catch {};
    self.applyAfterLoad();
    self.invalidate();
}

/// 第 `idx` 项的 `\\名字`。
pub fn uncOf(self: *const App, buf: []u16, idx: u32) ?[]u16 {
    if (infoOf(self, idx)) |i| if (i.kind != .computer) return null; // 设备没有 UNC 路径
    const n = self.list.name(idx);
    if (n.len + 2 > buf.len) return null;
    buf[0] = '\\';
    buf[1] = '\\';
    @memcpy(buf[2..][0..n.len], n);
    return buf[0 .. n.len + 2];
}

fn addInfo(self: *App, name: []const u16, kind: Kind, url: []const u16) !void {
    const n = try self.gpa.dupe(u16, name);
    errdefer self.gpa.free(n);
    const u = try self.gpa.dupe(u16, url);
    errdefer self.gpa.free(u);
    try self.net_info.append(self.gpa, .{ .name = n, .kind = kind, .url = u });
}

/// 打开焦点项：计算机进 `\\名字`，设备打开它的网页。返回 true 表示处理了。
pub fn openFocused(self: *App) bool {
    if (!active(self)) return false;
    const row = self.focus orelse return true;
    if (infoOf(self, self.list.order.items[row])) |i| if (i.kind != .computer) {
        if (i.url.len == 0) {
            self.setNotice("这个设备没有提供网页", .{}, false);
            return true;
        }
        var ub: [600]u16 = undefined;
        if (i.url.len >= ub.len) return true;
        @memcpy(ub[0..i.url.len], i.url);
        ub[i.url.len] = 0;
        _ = win32.ShellExecuteW(self.hwnd, null, ub[0..i.url.len :0], null, null, win32.SW_SHOWNORMAL);
        return true;
    };
    var buf: [300]u16 = undefined;
    const p = uncOf(self, &buf, self.list.order.items[row]) orelse return true;
    const d = self.gpa.dupe(u16, p) catch return true;
    defer self.gpa.free(d);
    self.navigate(d, .push) catch |e| self.report(e);
    return true;
}
