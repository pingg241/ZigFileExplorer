//! `\\server` 视图：列出服务器上的共享文件夹（资源管理器在地址栏输入 `\\server` 时也是这样）。
//!
//! 共享列表在后台线程用 NetShareEnum 取（服务器不在线时这个调用要等网络超时，不能卡住界面），
//! 取完发 WM_NET_DONE 回 UI 线程。条目都是文件夹，完整路径 = `\\server\共享名`，
//! 所以打开、新标签页打开、复制路径、Shell 右键菜单（映射网络驱动器等）都直接可用；
//! 删除、重命名、新建、粘贴这些在这里不做（对象是共享本身，不是文件）。
//! ADMIN$、C$ 这种管理共享标成隐藏项，显示隐藏项时才看得到。

const std = @import("std");
const core = @import("core");
const win32 = @import("../platform/win/win32.zig");
const netshare = @import("../platform/win/netshare.zig");
const wsl = @import("../platform/win/wsl.zig");
const split_mod = @import("split.zig");
const Loader = @import("loader.zig").Loader;
const App = @import("App.zig");

pub const WM_NET_DONE = win32.WM_APP + 14;

/// 当前文件夹是不是 `\\server`。
pub fn active(self: *const App) bool {
    return core.path.server(self.path.items) != null;
}

/// 路径是 `\\server` 或 `\\server\` 时返回去掉结尾反斜杠的写法。
pub fn normalize(p: []const u16) ?[]const u16 {
    if (wsl.isRoot(p)) return wsl.root();
    const n = core.path.server(p) orelse return null;
    return p[0..n];
}

const Job = struct {
    gpa: std.mem.Allocator,
    hwnd: win32.HWND,
    owner: *const Loader,
    generation: u32,
    arena: std.heap.ArenaAllocator,
    server: [:0]const u16,
    shares: std.ArrayList(netshare.Share) = .empty,
    failed: bool = false,
    code: u32 = 0,
    ns: u64 = 0,

    fn run(j: *Job) void {
        const t0 = App.qpc();
        j.list() catch {
            j.failed = true;
        };
        j.ns = App.nsSince(t0);
        if (!win32.PostMessageW(j.hwnd, WM_NET_DONE, 0, @bitCast(@intFromPtr(j))).toBool()) j.destroy();
    }

    fn list(j: *Job) !void {
        const a = j.arena.allocator();
        if (!wsl.isRoot(j.server)) return netshare.list(a, j.server, &j.shares, &j.code);
        var reader = wsl.Reader.open() orelse return;
        defer reader.close();
        var buf: [256]u16 = undefined;
        while (reader.next(&buf)) |name| {
            try j.shares.append(a, .{ .name = try a.dupe(u16, name), .special = false });
        }
    }

    fn destroy(j: *Job) void {
        var a = j.arena;
        a.deinit();
        j.gpa.destroy(j);
    }
};

/// 清空列表，后台去取共享列表。
pub fn load(self: *App) !void {
    self.list.deinit(self.gpa);
    self.list = .{};
    self.status = .loading;
    errdefer {
        self.status = .idle;
        self.invalidate();
    }
    try self.resetSelection();
    self.invalidate();

    const j = try self.gpa.create(Job);
    j.* = .{
        .gpa = self.gpa,
        .hwnd = self.hwnd,
        .owner = self.loader,
        .generation = self.loader.currentGeneration(),
        .arena = .init(self.gpa),
        .server = undefined,
    };
    j.server = j.arena.allocator().dupeSentinel(u16, self.path.items, 0) catch |e| {
        j.destroy();
        return e;
    };
    const t = std.Thread.spawn(.{ .stack_size = 256 * 1024 }, Job.run, .{j}) catch |e| {
        j.destroy();
        return e;
    };
    t.detach();
}

/// 只交给发起该次请求的栏；切换标签页、刷新或再次打开同一服务器，都不接受旧结果。
pub fn onDone(self: *App, lp: win32.LPARAM) void {
    const j: *Job = @ptrFromInt(@as(usize, @bitCast(lp)));
    defer j.destroy();
    if (waiting(self, j)) return apply(self, j);
    if (split_mod.isOn(self)) {
        const sv = split_mod.enter(self);
        defer split_mod.leave(self, sv);
        if (waiting(self, j)) apply(self, j);
    }
}

fn waiting(self: *const App, j: *const Job) bool {
    return self.loader == j.owner and self.loader.isCurrent(j.generation) and
        self.status == .loading and active(self) and App.eqlIgnoreCase(self.path.items, j.server);
}

fn apply(self: *App, j: *Job) void {
    if (j.failed) {
        self.status = .idle;
        var tb: [300]u8 = undefined;
        const why = netshare.errorText(j.code, &tb);
        var sb: [300]u8 = undefined;
        const srv = std.unicode.utf16LeToUtf8(&sb, j.server[0..@min(j.server.len, 90)]) catch 0;
        if (why.len > 0) {
            self.setNotice("无法列出 {s} 上的共享：{s}（错误 {d}）", .{ sb[0..srv], why, j.code }, true);
        } else {
            self.setNotice("无法列出 {s} 上的共享（错误 {d}）", .{ sb[0..srv], j.code }, true);
        }
        self.invalidate();
        return;
    }
    for (j.shares.items) |s| {
        self.list.append(self.gpa, s.name, .{ .attrs = .{ .DIRECTORY = true, .HIDDEN = s.special }, .size = 0, .mtime = 0 }) catch |e| return self.report(e);
    }
    self.sortList() catch |e| return self.report(e);
    self.status = .{ .ok = .{ .elapsed_ns = j.ns } };
    self.resetSelection() catch {};
    self.applyAfterLoad();
    self.invalidate();
}

/// “映射网络驱动器”：系统对话框；连上以后回到“此电脑”能看到新盘符。
pub fn mapDrive(self: *App) void {
    const rc = netshare.connectDialog(self.hwnd);
    if (rc == 0) {
        if (self.path.items.len == 0) self.loadDrives() catch |e| self.report(e);
        return self.setNotice("已映射网络驱动器", .{}, false);
    }
    if (rc != netshare.ERROR_CANCELLED and rc != 0xFFFFFFFF) self.setNotice("映射网络驱动器失败（错误 {d}）", .{rc}, true);
}

pub fn disconnectDrive(self: *App) void {
    const rc = netshare.disconnectDialog(self.hwnd);
    if (rc == 0) {
        if (self.path.items.len == 0) self.loadDrives() catch |e| self.report(e);
        return;
    }
    if (rc != netshare.ERROR_CANCELLED and rc != 0xFFFFFFFF) self.setNotice("断开网络驱动器失败（错误 {d}）", .{rc}, true);
}
