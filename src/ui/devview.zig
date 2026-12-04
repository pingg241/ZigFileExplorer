//! 手机、相机这类便携设备（MTP）：在“此电脑”里和驱动器列在一起，双击进去像普通文件夹一样浏览、
//! 打开、复制进出、删除、重命名、新建文件夹、拖放、右键菜单。底层见 platform/win/shellns.zig。
//!
//! 路径写成 `此电脑\设备名\内部共享存储空间\DCIM`（不是文件系统路径，地址栏里也可以这样输入）。
//! 列表第 i 项（按加载顺序，不随排序变）对应 `App.dev.pidls[i]`：这一项在 Shell 里的绝对 PIDL，
//! 复制 / 剪切 / 删除 / 属性 / 拖出都用它交给 Shell，和资源管理器里操作手机一模一样
//! （系统自己的进度框，删除不进回收站——手机上本来就没有回收站）。
//! 设备读得慢（MTP 每层都要问设备），所以列文件夹在后台线程里做；访问过的文件夹记下 PIDL，
//! 后退、上一级、刷新不用从设备根一层层重新找。

const std = @import("std");
const core = @import("core");
const i18n = core.i18n;
const win32 = @import("../platform/win/win32.zig");
const shell = @import("../platform/win/shell.zig");
const shellns = @import("../platform/win/shellns.zig");
const App = @import("App.zig");

const L = std.unicode.utf8ToUtf16LeStringLiteral;
const ITEMIDLIST = shellns.ITEMIDLIST;

pub const WM_DEV_DONE = win32.WM_APP + 41;
pub const WM_DEV_CHANGE = win32.WM_APP + 42;
pub const WM_DEV_LIST = win32.WM_APP + 43;

pub const computer = L("此电脑");
const prefix = L("此电脑\\");

/// 每个窗格自己的状态（App.dev）。
pub const State = struct {
    /// 已经列出来的文件夹（绝对 PIDL）和它的路径
    folder: ?*ITEMIDLIST = null,
    folder_path: std.ArrayList(u16) = .empty,
    /// 列表第 i 项的绝对 PIDL
    pidls: std.ArrayList(*ITEMIDLIST) = .empty,
    notify: u32 = 0,
    gen: u32 = 0,
};

pub fn isDevPath(p: []const u16) bool {
    return p.len > prefix.len and std.mem.startsWith(u16, p, prefix) and p[prefix.len] != '\\';
}

pub fn active(self: *const App) bool {
    return isDevPath(self.path.items);
}

/// “此电脑” → 此电脑本身（空路径）。
pub fn isComputer(p: []const u16) bool {
    return std.mem.eql(u16, p, computer);
}

// ---------------------------------------------------------------- 设备列表（此电脑里显示）

const Device = struct { name: []u16, parsing: []u16 };
/// 上次列出来的设备（只在界面线程里读写）
var devices: std.ArrayList(Device) = .empty;
var listing = false;

/// 此电脑列表里的这一项是设备（不是“C:”这样的驱动器）。
pub fn isDeviceRow(name: []const u16) bool {
    return !(name.len == 2 and name[1] == ':');
}

/// 设备的解析名（图标用）。
pub fn parsingOf(name: []const u16) ?[]const u16 {
    for (devices.items) |d| if (std.mem.eql(u16, d.name, name)) return d.parsing;
    return null;
}

/// 把已知的设备加进此电脑的列表（loadDrives 调），并在后台重新列一次。
pub fn appendDevices(self: *App) !void {
    for (devices.items) |d| try self.list.append(self.gpa, d.name, .{ .attrs = .{ .DIRECTORY = true }, .size = 0, .mtime = 0 });
    refreshList(self);
}

const ListJob = struct {
    gpa: std.mem.Allocator,
    hwnd: win32.HWND,
    found: std.ArrayList(shellns.Child) = .empty,

    fn run(j: *ListJob) void {
        const co = win32.CoInitializeEx(null, win32.COINIT_APARTMENTTHREADED | win32.COINIT_DISABLE_OLE1DDE);
        shellns.devices(j.gpa, &j.found) catch {};
        if (co >= 0) win32.CoUninitialize();
        if (!win32.PostMessageW(j.hwnd, WM_DEV_LIST, 0, @bitCast(@intFromPtr(j))).toBool()) j.destroy();
    }

    fn destroy(j: *ListJob) void {
        shellns.freeChildren(j.gpa, &j.found);
        j.gpa.destroy(j);
    }
};

pub fn refreshList(self: *App) void {
    if (listing) return;
    const j = self.gpa.create(ListJob) catch return;
    j.* = .{ .gpa = self.gpa, .hwnd = self.hwnd };
    const t = std.Thread.spawn(.{ .stack_size = 256 * 1024 }, ListJob.run, .{j}) catch return self.gpa.destroy(j);
    t.detach();
    listing = true;
}

pub fn onList(self: *App, lp: win32.LPARAM) void {
    const j: *ListJob = @ptrFromInt(@as(usize, @bitCast(lp)));
    defer j.destroy();
    listing = false;
    var same = j.found.items.len == devices.items.len;
    if (same) for (j.found.items, devices.items) |f, d| {
        if (!std.mem.eql(u16, f.name, d.name)) same = false;
    };
    if (same) return;
    for (devices.items) |d| {
        self.gpa.free(d.name);
        self.gpa.free(d.parsing);
    }
    devices.clearRetainingCapacity();
    for (j.found.items) |*f| {
        devices.append(self.gpa, .{ .name = f.name, .parsing = f.parsing }) catch break;
        f.name = &.{};
        f.parsing = &.{};
    }
    clearCache();
    // 插上 / 拔掉了设备：此电脑开着就重列（导航窗格也重建）
    if (@import("drivesview.zig").active(self)) self.loadDrives() catch |e| self.report(e);
    self.nav.devicesChanged(self.gpa);
    self.invalidate();
}

/// 导航窗格“此电脑”下面列的设备名。
pub fn names() []const Device {
    return devices.items;
}

// ---------------------------------------------------------------- 访问过的文件夹

const Cached = struct { path: []u16 = &.{}, pidl: ?*ITEMIDLIST = null };
var cache: [32]Cached = @splat(.{});
var cache_next: usize = 0;

fn clearCache() void {
    for (&cache) |*c| {
        std.heap.page_allocator.free(c.path);
        shellns.free(c.pidl);
        c.* = .{};
    }
}

fn cachePut(path: []const u16, pidl: *const ITEMIDLIST) void {
    for (&cache) |*c| if (c.pidl != null and std.mem.eql(u16, c.path, path)) return;
    const p = std.heap.page_allocator.dupe(u16, path) catch return;
    const id = shellns.clone(pidl) orelse return std.heap.page_allocator.free(p);
    const c = &cache[cache_next];
    std.heap.page_allocator.free(c.path);
    shellns.free(c.pidl);
    c.* = .{ .path = p, .pidl = id };
    cache_next = (cache_next + 1) % cache.len;
}

/// 路径最长的、记过 PIDL 的那一级（不含设备根之上）：返回它的 PIDL 副本和剩下的路径。
fn nearest(path: []const u16) ?struct { pidl: *ITEMIDLIST, rest: []const u16 } {
    var best: ?*const Cached = null;
    for (&cache) |*c| {
        if (c.pidl == null or c.path.len > path.len) continue;
        if (!std.mem.eql(u16, c.path, path[0..c.path.len])) continue;
        if (c.path.len < path.len and path[c.path.len] != '\\') continue;
        if (best == null or c.path.len > best.?.path.len) best = c;
    }
    const b = best orelse return null;
    const id = shellns.clone(b.pidl.?) orelse return null;
    return .{ .pidl = id, .rest = path[b.path.len..] };
}

// ---------------------------------------------------------------- 列文件夹

const Job = struct {
    gpa: std.mem.Allocator,
    hwnd: win32.HWND,
    gen: u32,
    /// 整个路径（此电脑\设备\…）
    path: []u16,
    /// 从哪一级开始找（缓存里的；null = 从设备根找）
    start: ?*ITEMIDLIST = null,
    rest_at: usize = 0,
    kids: std.ArrayList(shellns.Child) = .empty,
    folder: ?*ITEMIDLIST = null,
    err: ?anyerror = null,
    t0: i64 = 0,
    ns: u64 = 0,

    fn run(j: *Job) void {
        const co = win32.CoInitializeEx(null, win32.COINIT_APARTMENTTHREADED | win32.COINIT_DISABLE_OLE1DDE);
        j.work() catch |e| {
            j.err = e;
        };
        if (co >= 0) win32.CoUninitialize();
        j.ns = App.nsSince(j.t0);
        if (!win32.PostMessageW(j.hwnd, WM_DEV_DONE, 0, @bitCast(@intFromPtr(j))).toBool()) j.destroy();
    }

    fn work(j: *Job) !void {
        if (j.start) |s| {
            j.start = null;
            if (shellns.walk(j.gpa, s, j.path[j.rest_at..])) |f| {
                if (shellns.children(j.gpa, f, true, &j.kids)) {
                    j.folder = f;
                    return;
                } else |_| {
                    shellns.free(f);
                    shellns.freeChildren(j.gpa, &j.kids);
                    j.kids = .empty;
                }
            } else |_| {}
            // 记下的 PIDL 失效了（设备重新连接过）：从设备根重新找
        }
        const after = j.path[prefix.len..];
        const cut = std.mem.indexOfScalar(u16, after, '\\') orelse after.len;
        const dev_name = after[0..cut];
        var devs: std.ArrayList(shellns.Child) = .empty;
        defer shellns.freeChildren(j.gpa, &devs);
        try shellns.devices(j.gpa, &devs);
        var root: ?*ITEMIDLIST = null;
        for (devs.items) |d| if (std.mem.eql(u16, d.name, dev_name)) {
            root = shellns.clone(d.pidl) orelse return error.OutOfMemory;
            break;
        };
        const f = try shellns.walk(j.gpa, root orelse return error.FileNotFound, after[cut..]);
        errdefer shellns.free(f);
        try shellns.children(j.gpa, f, true, &j.kids);
        j.folder = f;
    }

    fn destroy(j: *Job) void {
        shellns.free(j.start);
        shellns.free(j.folder);
        shellns.freeChildren(j.gpa, &j.kids);
        j.gpa.free(j.path);
        j.gpa.destroy(j);
    }
};

/// 不在设备里了：放掉 PIDL、停止监视。
pub fn clear(self: *App) void {
    clearState(&self.dev);
}

fn clearState(s: *State) void {
    shellns.unwatch(s.notify);
    s.notify = 0;
    for (s.pidls.items) |p| shellns.free(p);
    s.pidls.clearRetainingCapacity();
    shellns.free(s.folder);
    s.folder = null;
    s.folder_path.clearRetainingCapacity();
}

pub fn deinitState(s: *State, gpa: std.mem.Allocator) void {
    clearState(s);
    s.pidls.deinit(gpa);
    s.folder_path.deinit(gpa);
}

pub fn load(self: *App, silent: bool) !void {
    const s = &self.dev;
    s.gen +%= 1;
    const p = self.path.items;
    const j = try self.gpa.create(Job);
    errdefer self.gpa.destroy(j);
    j.* = .{ .gpa = self.gpa, .hwnd = self.hwnd, .gen = s.gen, .path = try self.gpa.dupe(u16, p), .t0 = App.qpc() };
    errdefer self.gpa.free(j.path);
    // 进的是刚列出来的文件夹里的子文件夹：直接用那一项的 PIDL
    if (s.folder != null and p.len > s.folder_path.items.len and std.mem.eql(u16, p[0..s.folder_path.items.len], s.folder_path.items) and p[s.folder_path.items.len] == '\\') {
        const tail = p[s.folder_path.items.len + 1 ..];
        const cut = std.mem.indexOfScalar(u16, tail, '\\') orelse tail.len;
        for (0..self.list.len()) |i| {
            if (i >= s.pidls.items.len) break;
            if (!std.mem.eql(u16, self.list.name(@intCast(i)), tail[0..cut])) continue;
            j.start = shellns.clone(s.pidls.items[i]);
            j.rest_at = s.folder_path.items.len + 1 + cut;
            break;
        }
    }
    if (j.start == null) if (nearest(p)) |n| {
        j.start = n.pidl;
        j.rest_at = p.len - n.rest.len;
    };
    if (!silent) {
        clear(self);
        self.list.deinit(self.gpa);
        self.list = .{};
        try self.resetSelection();
    }
    self.status = .loading;
    self.invalidate();
    const t = std.Thread.spawn(.{ .stack_size = 512 * 1024 }, Job.run, .{j}) catch |e| {
        shellns.free(j.start);
        return e;
    };
    t.detach();
}

pub fn onDone(self: *App, lp: win32.LPARAM) void {
    const j: *Job = @ptrFromInt(@as(usize, @bitCast(lp)));
    defer j.destroy();
    if (current(self, j)) return apply(self, j);
    const split_mod = @import("split.zig");
    if (split_mod.isOn(self)) {
        const sv = split_mod.enter(self);
        defer split_mod.leave(self, sv);
        if (current(self, j)) apply(self, j);
    }
}

fn current(self: *const App, j: *const Job) bool {
    return j.gen == self.dev.gen and active(self) and std.mem.eql(u16, self.path.items, j.path);
}

fn apply(self: *App, j: *Job) void {
    if (j.err) |e| {
        self.status = .{ .failed = switch (e) {
            error.FileNotFound => error.FileNotFound,
            error.OutOfMemory => error.OutOfMemory,
            else => error.Unexpected,
        } };
        clear(self);
        self.list.deinit(self.gpa);
        self.list = .{};
        self.resetSelection() catch {};
        if (e == error.FileNotFound) {
            self.setNotice("找不到这个设备或文件夹（设备拔掉了、锁屏了，或者手机上没选“文件传输”）", .{}, true);
        } else self.setNotice("读不了设备上的这个文件夹（{t}）", .{e}, true);
        self.invalidate();
        return;
    }
    clear(self);
    const s = &self.dev;
    s.folder = j.folder;
    j.folder = null;
    s.folder_path.appendSlice(self.gpa, j.path) catch {};
    cachePut(j.path, s.folder.?);
    self.list.deinit(self.gpa);
    self.list = .{};
    s.pidls.ensureTotalCapacity(self.gpa, j.kids.items.len) catch |e| return self.report(e);
    // PIDL 转给 s.pidls，名字拷进列表；剩下的（加列表失败时）照常由 j.destroy 放掉
    var moved: usize = 0;
    defer {
        for (j.kids.items[0..moved]) |k| {
            self.gpa.free(k.name);
            self.gpa.free(k.parsing);
        }
        j.kids.replaceRangeAssumeCapacity(0, moved, &.{});
    }
    for (j.kids.items) |k| {
        self.list.append(self.gpa, k.name, .{ .attrs = .{ .DIRECTORY = k.folder, .HIDDEN = k.hidden }, .size = k.size, .mtime = k.mtime }) catch |e| return self.report(e);
        s.pidls.appendAssumeCapacity(k.pidl);
        moved += 1;
    }
    s.notify = shellns.watch(self.hwnd, s.folder.?, WM_DEV_CHANGE);
    self.sortList() catch |e| return self.report(e);
    self.status = .{ .ok = .{ .elapsed_ns = j.ns } };
    self.resetSelection() catch {};
    self.applyAfterLoad();
    self.invalidate();
}

/// Shell 说设备上的这个文件夹变了：过一会儿静默重列（和文件夹监视一样防抖）。
pub fn onChange(self: *App, wp: win32.WPARAM, lp: win32.LPARAM) void {
    shellns.ackChange(wp, lp);
    if (!active(self)) return;
    self.refresh_pending = true;
    _ = win32.SetTimer(self.hwnd, App.timer_refresh, 400, null);
}

/// 自己让 Shell 做了复制 / 删除这类事以后：Shell 在别的线程里做，变更通知不一定来，隔一会儿再列一次。
fn refreshSoon(self: *App) void {
    self.refresh_pending = true;
    _ = win32.SetTimer(self.hwnd, App.timer_refresh, 1500, null);
}

// ---------------------------------------------------------------- 操作

pub fn pidlOf(self: *const App, idx: u32) ?*const ITEMIDLIST {
    if (!active(self) or idx >= self.dev.pidls.items.len) return null;
    return self.dev.pidls.items[idx];
}

/// Enter / 双击：文件夹进去，文件用关联程序打开（Shell 先取到临时文件夹）。
pub fn open(self: *App, idx: u32) void {
    const name = self.list.name(idx);
    if (self.list.items.items(.attrs)[idx].DIRECTORY) {
        var buf: [core.path.max_len]u16 = undefined;
        const full = core.path.join(&buf, self.path.items, name) catch return;
        return self.navigate(full, .push) catch |e| self.report(e);
    }
    const pidl = pidlOf(self, idx) orelse return;
    if (!shellns.open(self.hwnd, pidl)) self.setNotice("打不开“{f}”", .{std.unicode.fmtUtf16Le(name)}, true);
}

/// 选中项加进 Shell 的条目集合（右键菜单、复制、删除、属性、拖出）。
pub fn collect(self: *const App, set: *shell.ItemSet) !void {
    var it = self.selected.iterator(.{});
    while (it.next()) |idx| {
        const p = pidlOf(self, @intCast(idx)) orelse continue;
        const c = shellns.clone(p) orelse return error.OutOfMemory;
        set.pidls.append(self.gpa, c) catch |e| {
            shellns.free(c);
            return e;
        };
    }
}

/// 复制 / 剪切 / 删除 / 属性交给 Shell 以后：删除、剪切会改这个文件夹。
pub fn afterVerb(self: *App) void {
    if (active(self)) refreshSoon(self);
}

/// Ctrl+V：交给这个文件夹的 Shell 菜单里的“粘贴”（从电脑复制到手机走的就是这一条）。
pub fn paste(self: *App) void {
    const f = self.dev.folder orelse return;
    var set: shell.ItemSet = .{};
    defer set.deinit(self.gpa);
    if (shellns.clone(f)) |c| set.pidls.append(self.gpa, c) catch shellns.free(c);
    if (set.contextMenu(self.gpa, self.hwnd)) |cm| {
        defer cm.release();
        if (shell.invokeVerb(cm, self.hwnd, "paste", 0)) {
            refreshSoon(self);
            return;
        } else |_| {}
    } else |_| {}
    // 设备根这种项自己的菜单里没有“粘贴”：用文件夹背景菜单的
    const cm = shellns.backgroundMenu(f, self.hwnd) catch |e| return self.shellFailed(i18n.t("粘贴"), e);
    defer cm.release();
    shell.invokeVerb(cm, self.hwnd, "paste", 0) catch |e| return self.shellFailed(i18n.t("粘贴"), e);
    refreshSoon(self);
}

/// 文件夹空白处右键（粘贴、新建、属性……）。
pub fn backgroundMenu(self: *App, pt: win32.POINT) void {
    const f = self.dev.folder orelse return;
    const cm = shellns.backgroundMenu(f, self.hwnd) catch |e| return self.shellFailed(i18n.t("右键菜单"), e);
    defer cm.release();
    const menu = win32.CreatePopupMenu() orelse return;
    defer _ = win32.DestroyMenu(menu);
    const first: u32 = 1;
    cm.queryContextMenu(menu, first, 0x7FFF, shell.CMF_NORMAL) catch |e| return self.shellFailed(i18n.t("右键菜单"), e);
    self.menu_handler = shell.IContextMenu.Handler.init(cm);
    defer self.menu_handler.deinit();
    const id = win32.TrackPopupMenuEx(menu, win32.TPM_RETURNCMD | win32.TPM_RIGHTBUTTON, pt.x, pt.y, self.hwnd, null);
    if (id <= 0) return;
    shell.invokeId(cm, self.hwnd, @intCast(id), first, pt, 0) catch |e| return self.shellFailed(i18n.t("右键菜单里的命令"), e);
    refreshSoon(self);
}

/// 拖放目标：当前文件夹（`row` = null）或某个文件夹行的解析名，写进 `buf`。
pub fn dropTarget(self: *const App, idx: ?u32, buf: []u16) ?[:0]const u16 {
    const pidl: *const ITEMIDLIST = if (idx) |i| pidlOf(self, i) orelse return null else self.dev.folder orelse return null;
    const s = shellns.parsingName(pidl) orelse return null;
    defer win32.CoTaskMemFree(s);
    const z = std.mem.span(s);
    if (z.len >= buf.len) return null;
    @memcpy(buf[0..z.len], z);
    buf[z.len] = 0;
    return buf[0..z.len :0];
}

/// 原地改名提交。
pub fn rename(self: *App, old: []const u16, new: []const u16) void {
    var idx: ?u32 = null;
    for (0..self.list.len()) |i| if (std.mem.eql(u16, self.list.name(@intCast(i)), old)) {
        idx = @intCast(i);
        break;
    };
    const pidl = pidlOf(self, idx orelse return) orelse return;
    var nb: [core.path.max_len + 1]u16 = undefined;
    if (new.len >= nb.len) return;
    @memcpy(nb[0..new.len], new);
    nb[new.len] = 0;
    shellns.rename(self.hwnd, pidl, nb[0..new.len :0]) catch |e| return self.shellFailed(i18n.t("重命名"), e);
    self.keepOnly(new, false);
    self.reloadSilent();
}

/// Ctrl+Shift+N：新建文件夹（起一个还没用过的名字），然后进入重命名。
pub fn newFolder(self: *App) void {
    const f = self.dev.folder orelse return;
    var nb: [64]u16 = undefined;
    const base = i18n.T("新建文件夹");
    var name: []const u16 = base;
    var n: u32 = 2;
    while (exists(self, name) and n < 1000) : (n += 1) {
        @memcpy(nb[0..base.len], base);
        var tail: [16]u8 = undefined;
        const t = std.fmt.bufPrint(&tail, " ({d})", .{n}) catch break;
        for (t, 0..) |c, i| nb[base.len + i] = c;
        name = nb[0 .. base.len + t.len];
    }
    var zb: [80]u16 = undefined;
    @memcpy(zb[0..name.len], name);
    zb[name.len] = 0;
    shellns.newFolder(self.hwnd, f, zb[0..name.len :0]) catch |e| return self.shellFailed(i18n.t("新建文件夹"), e);
    self.keepOnly(name, true);
    self.reloadSilent();
}

fn exists(self: *const App, name: []const u16) bool {
    for (0..self.list.len()) |i| if (App.eqlIgnoreCase(self.list.name(@intCast(i)), name)) return true;
    return false;
}

/// 上一级：设备根的上一级是此电脑。
pub fn parent(p: []const u16) []const u16 {
    const cut = std.mem.lastIndexOfScalar(u16, p, '\\') orelse return &.{};
    return if (cut <= computer.len) &.{} else p[0..cut];
}

test isDevPath {
    try std.testing.expect(isDevPath(L("此电脑\\Pixel 7")));
    try std.testing.expect(isDevPath(L("此电脑\\Pixel 7\\内部共享存储空间\\DCIM")));
    try std.testing.expect(!isDevPath(L("此电脑")));
    try std.testing.expect(!isDevPath(L("此电脑\\")));
    try std.testing.expect(!isDevPath(L("C:\\此电脑\\x")));
}

test parent {
    try std.testing.expectEqualSlices(u16, L("此电脑\\Pixel"), parent(L("此电脑\\Pixel\\DCIM")));
    try std.testing.expectEqual(@as(usize, 0), parent(L("此电脑\\Pixel")).len);
}

test isDeviceRow {
    try std.testing.expect(!isDeviceRow(L("C:")));
    try std.testing.expect(isDeviceRow(L("Pixel 7")));
    try std.testing.expect(isDeviceRow(L("Canon EOS R6")));
}
