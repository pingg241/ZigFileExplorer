//! 导航窗格里的“快速访问”固定项：后台线程读 Shell 的快速访问文件夹（见 platform/win/quickaccess.zig），
//! 读完发消息回 UI 线程插进导航树。启动时读一次；窗口重新激活时（可能在资源管理器里改过）、
//! 执行过 Shell 菜单命令或者“固定 / 取消固定”命令之后再读，两次之间至少隔 2 秒。

const std = @import("std");
const win32 = @import("../platform/win/win32.zig");
const shell = @import("../platform/win/shell.zig");
const quickaccess = @import("../platform/win/quickaccess.zig");
const core = @import("core");
const App = @import("App.zig");
const recentview = @import("recentview.zig");

pub const WM_QUICK_DONE = win32.WM_APP + 12;
const min_interval_ms: u64 = 2000;

const Result = struct {
    arena: std.heap.ArenaAllocator,
    items: []quickaccess.Item = &.{},
};

var last_ms: u64 = 0;
var running = std.atomic.Value(bool).init(false);

/// 重新读快速访问（`force` = 不管多久以前读过）。
pub fn refresh(self: *App, force: bool) void {
    const now = win32.GetTickCount64();
    if (!force and now -% last_ms < min_interval_ms) return;
    if (running.swap(true, .acq_rel)) return;
    last_ms = now;
    const t = std.Thread.spawn(.{ .stack_size = 512 * 1024 }, run, .{ self.gpa, self.hwnd }) catch {
        running.store(false, .release);
        return;
    };
    t.detach();
}

fn run(gpa: std.mem.Allocator, hwnd: win32.HWND) void {
    defer running.store(false, .release);
    const co = win32.CoInitializeEx(null, win32.COINIT_APARTMENTTHREADED | win32.COINIT_DISABLE_OLE1DDE);
    defer if (co >= 0) win32.CoUninitialize();
    const r = gpa.create(Result) catch return;
    r.* = .{ .arena = .init(gpa) };
    r.items = quickaccess.list(r.arena.allocator()) catch &.{};
    if (!win32.PostMessageW(hwnd, WM_QUICK_DONE, 0, @bitCast(@intFromPtr(r))).toBool()) {
        r.arena.deinit();
        gpa.destroy(r);
    }
}

pub fn onDone(self: *App, lp: win32.LPARAM) void {
    const r: *Result = @ptrFromInt(@as(usize, @bitCast(lp)));
    defer {
        r.arena.deinit();
        self.gpa.destroy(r);
    }
    self.nav.setPinned(self.gpa, r.items);
    // 存一份路径给主文件夹；正开着主文件夹就重新列一遍（保留选中和滚动位置）
    for (self.quick_paths.items) |q| self.gpa.free(q);
    self.quick_paths.clearRetainingCapacity();
    for (r.items) |it| {
        const q = self.gpa.dupe(u16, it.path) catch break;
        self.quick_paths.append(self.gpa, q) catch {
            self.gpa.free(q);
            break;
        };
    }
    if (recentview.home(self)) self.navigate(recentview.home_path, .silent) catch |e| self.report(e);
    self.invalidate();
}

/// 把选中的文件夹（没选文件夹时是当前文件夹）固定到快速访问 / 取消固定。
pub fn pin(self: *App, on: bool) void {
    var set: shell.ItemSet = .{};
    defer set.deinit(self.gpa);
    var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var paths: std.ArrayList([]const u16) = .empty;
    const buf = self.gpa.create([core.path.max_len + 1]u16) catch return;
    defer self.gpa.destroy(buf);
    const attrs = self.list.items.items(.attrs);
    var it = self.selected.iterator(.{});
    while (it.next()) |idx| {
        if (!attrs[idx].DIRECTORY) continue;
        const p = self.fullPathZ(buf, @intCast(idx)) orelse continue;
        set.add(self.gpa, p) catch return;
        paths.append(arena, arena.dupe(u16, p) catch return) catch return;
    }
    if (set.pidls.items.len == 0) {
        const p = self.path.items;
        if (p.len == 0 or p.len >= buf.len) return self.setNotice("选一个文件夹再固定", .{}, true);
        @memcpy(buf[0..p.len], p);
        buf[p.len] = 0;
        set.add(self.gpa, buf[0..p.len :0]) catch return;
        paths.append(arena, p) catch return;
    }
    const what = if (on) "固定到快速访问" else "从快速访问取消固定";
    if (on) {
        const cm = set.contextMenu(self.gpa, self.hwnd) catch |e| return self.shellFailed(what, e);
        defer cm.release();
        shell.invokeVerb(cm, self.hwnd, "pintohome", 0) catch |e| return self.shellFailed(what, e);
    } else {
        // 取消固定要用快速访问里那一项自己的菜单
        _ = quickaccess.unpin(self.gpa, self.hwnd, paths.items) catch |e| {
            if (e == error.NotPinned) return self.setNotice("快速访问里没有这个文件夹", .{}, true);
            return self.shellFailed(what, e);
        };
    }
    refresh(self, true);
}
