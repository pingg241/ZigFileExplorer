//! “网络”视图：局域网里找到的计算机（platform/win/netdiscover.zig 在后台线程发 WS-Discovery）。
//! 每台计算机是一个文件夹，打开就是 `\\名字`（netview.zig 列出它的共享）。
//! 找的过程要等对方回复（最多 2 秒），所以在后台做，完了发 WM_NETWORK_DONE。

const std = @import("std");
const core = @import("core");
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
    for (j.result.computers.items) |c| {
        self.list.append(self.gpa, c.name, .{ .attrs = .{ .DIRECTORY = true }, .size = 0, .mtime = 0 }) catch |e| return self.report(e);
    }
    self.sortList() catch |e| return self.report(e);
    self.status = .{ .ok = .{ .elapsed_ns = j.ns } };
    self.resetSelection() catch {};
    self.applyAfterLoad();
    self.invalidate();
}

/// 第 `idx` 项的 `\\名字`。
pub fn uncOf(self: *const App, buf: []u16, idx: u32) ?[]u16 {
    const n = self.list.name(idx);
    if (n.len + 2 > buf.len) return null;
    buf[0] = '\\';
    buf[1] = '\\';
    @memcpy(buf[2..][0..n.len], n);
    return buf[0 .. n.len + 2];
}

/// 打开焦点项：进 `\\名字`。返回 true 表示处理了。
pub fn openFocused(self: *App) bool {
    if (!active(self)) return false;
    const row = self.focus orelse return true;
    var buf: [300]u16 = undefined;
    const p = uncOf(self, &buf, self.list.order.items[row]) orelse return true;
    const d = self.gpa.dupe(u16, p) catch return true;
    defer self.gpa.free(d);
    self.navigate(d, .push) catch |e| self.report(e);
    return true;
}
