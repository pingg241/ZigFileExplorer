//! 压缩包视图：双击 .zip、.tar、.tar.gz / .tgz、.tar.xz / .txz、.tar.zst / .tzst
//! （或在地址栏输入 `…\a.zip\子文件夹`）像文件夹一样打开，和资源管理器一样。
//!
//! 路径照常写在 `App.path` 里（`C:\下载\a.zip\docs`），`App.zip` 缓存当前打开的压缩包（映射在内存里），
//! 在同一个压缩包里进出文件夹不重新读。压缩包是只读的：
//!   * Enter / 双击文件夹：进入；双击文件：解压到临时文件夹后用关联程序打开；
//!   * 右键“解压到…”、空白处“全部解压”：多线程解压到压缩包旁边的同名文件夹，然后打开它。

const std = @import("std");
const core = @import("core");
const i18n = core.i18n;
const win32 = @import("../platform/win/win32.zig");
const ziparchive = @import("../platform/win/ziparchive.zig");
const zipcreate = @import("../platform/win/zipcreate.zig");
const tarcreate = @import("../platform/win/tarcreate.zig");
const sevenzipcreate = @import("../platform/win/sevenzipcreate.zig");
const App = @import("App.zig");

const L = std.unicode.utf8ToUtf16LeStringLiteral;

pub fn active(self: *const App) bool {
    const z = self.zip orelse return false;
    const p = self.path.items;
    return p.len >= z.path.len and (p.len == z.path.len or p[z.path.len] == '\\') and
        std.ascii.eqlIgnoreCase(std.mem.sliceAsBytes(p[0..z.path.len]), std.mem.sliceAsBytes(z.path));
}

/// 当前所在的压缩包内文件夹（`\` 分隔，根为空）。
pub fn inner(self: *const App) []const u16 {
    const z = self.zip orelse return &.{};
    const p = self.path.items;
    if (p.len <= z.path.len + 1) return &.{};
    var r = p[z.path.len + 1 ..];
    while (r.len > 0 and r[r.len - 1] == '\\') r = r[0 .. r.len - 1];
    return r;
}

pub fn close(self: *App) void {
    if (self.zip) |z| z.close();
    self.zip = null;
}

/// `zip_len`：`App.path` 里压缩包文件那一段的长度（ziparchive.splitPath 的结果）。
pub fn load(self: *App, zip_len: usize) !void {
    const zpath = self.path.items[0..zip_len];
    if (self.zip) |z| {
        if (!std.ascii.eqlIgnoreCase(std.mem.sliceAsBytes(z.path), std.mem.sliceAsBytes(zpath))) close(self);
    }
    self.list.deinit(self.gpa);
    self.list = .{};
    if (self.zip == null) {
        const t0 = App.qpc();
        self.zip = ziparchive.Archive.open(self.gpa, zpath) catch |e| {
            self.status = .{ .ok = .{ .elapsed_ns = 0 } };
            switch (e) {
                error.ArchiveTooBig, error.UnsupportedArchive, error.EncryptedArchive, error.RarUnavailable => archiveError(self, e),
                else => self.setNotice("无法打开压缩包：{t}", .{e}, true),
            }
            try self.resetSelection();
            self.invalidate();
            return;
        };
        self.zip_open_ns = App.nsSince(t0);
    }
    const t1 = App.qpc();
    const z = self.zip.?;
    const in = inner(self);
    if (!z.hasDir(in)) self.setNotice("压缩包里没有这个文件夹", .{}, true);
    try z.listDir(self.gpa, in, &self.list);
    try self.sortList();
    self.status = .{ .ok = .{ .elapsed_ns = self.zip_open_ns + App.nsSince(t1) } };
    self.zip_open_ns = 0;
    try self.resetSelection();
    self.applyAfterLoad();
    self.invalidate();
}

fn archiveError(self: *App, e: anyerror) void {
    switch (e) {
        error.ArchiveTooBig => self.setNotice("这个压缩包解开后超过 {d} GiB，请用别的工具解压", .{ziparchive.max_unpacked >> 30}, true),
        error.UnsupportedArchive => self.setNotice("这个压缩包用了还不支持的压缩方法（7z 支持 LZMA、LZMA2、Deflate、BCJ、BCJ2、ARM64、Delta 和不压缩）", .{}, true),
        error.EncryptedArchive => self.setNotice("加了密码的压缩包还打不开", .{}, true),
        error.RarUnavailable => self.setNotice("这台电脑的 Windows 没有 RAR 解压组件（Windows 11 23H2 起自带），请用别的工具打开", .{}, true),
        error.BadArchive => self.setNotice("压缩包已损坏", .{}, true),
        else => self.report(e),
    }
}

/// 双击文件：解压到 %TEMP%\zfe-zip\<随机>\ 再打开（资源管理器也是这么做的）。
pub fn openEntry(self: *App, idx: u32) void {
    const z = self.zip orelse return;
    var tmp: [core.path.max_len + 1]u16 = undefined;
    const tn = win32.GetTempPathW(@intCast(tmp.len), &tmp);
    if (tn == 0 or tn > 200) return;
    var dest: std.ArrayList(u16) = .empty;
    defer dest.deinit(self.gpa);
    dest.appendSlice(self.gpa, tmp[0..tn]) catch return;
    var hex: [32]u8 = undefined;
    const tag = std.fmt.bufPrint(&hex, "zfe-zip\\{x}", .{@as(u64, @bitCast(App.qpc()))}) catch return;
    for (tag) |c| dest.append(self.gpa, c) catch return;
    const name = self.list.name(idx);
    var stats: ziparchive.Stats = .{};
    ziparchive.extract(self.gpa, z, &.{name}, inner(self), dest.items, 1, &stats) catch |e| return archiveError(self, e);
    if (stats.files.load(.monotonic) == 0) return self.setNotice("无法解压“{f}”", .{std.unicode.fmtUtf16Le(name)}, true);
    dest.append(self.gpa, '\\') catch return;
    dest.appendSlice(self.gpa, name) catch return;
    dest.append(self.gpa, 0) catch return;
    _ = win32.ShellExecuteW(self.hwnd, null, dest.items[0 .. dest.items.len - 1 :0], null, null, win32.SW_SHOWNORMAL);
}

/// 解压到压缩包旁边的同名文件夹（`a.zip` → `a\`）。`selection_only` 为 false 时解压当前文件夹里的全部。
pub fn extractHere(self: *App, selection_only: bool) void {
    const z = self.zip orelse return;
    const gpa = self.gpa;
    var picks: std.ArrayList([]const u16) = .empty;
    defer picks.deinit(gpa);
    if (selection_only) {
        var it = self.selected.iterator(.{});
        while (it.next()) |i| picks.append(gpa, self.list.name(@intCast(i))) catch return;
        if (picks.items.len == 0) return;
    }
    // 目标：压缩包所在文件夹\压缩包名（去掉 .zip）
    const zp = z.path;
    const stem = zp[0 .. zp.len - (core.filetype.archiveExtLen(zp) orelse 4)];
    var dest: std.ArrayList(u16) = .empty;
    defer dest.deinit(gpa);
    dest.appendSlice(gpa, stem) catch return;
    var stats: ziparchive.Stats = .{};
    const t0 = App.qpc();
    const threads = @min(16, std.Thread.getCpuCount() catch 4);
    ziparchive.extract(gpa, z, picks.items, inner(self), dest.items, threads, &stats) catch |e| return archiveError(self, e);
    const ms = @as(f64, @floatFromInt(App.nsSince(t0))) / std.time.ns_per_ms;
    const files = stats.files.load(.monotonic);
    const failed = stats.failed.load(.monotonic);
    const skipped = stats.skipped.load(.monotonic);
    // 解压完打开目标文件夹（资源管理器“完成时显示提取的文件”默认勾选）
    self.navigate(dest.items, .push) catch |e| return self.report(e);
    if (failed > 0 or skipped > 0) {
        self.setNotice("已解压 {d} 个文件，用时 {d:.0} ms；{d} 个已存在没有覆盖，{d} 个失败", .{ files, ms, skipped, failed }, true);
    } else {
        self.setNotice("已解压 {d} 个文件，用时 {d:.0} ms", .{ files, ms }, false);
    }
}

// ---- 压缩为 ZIP / TAR / TAR.GZ / 7z 文件

pub const NewKind = enum {
    zip,
    tar,
    tar_gz,
    sevenz,

    fn ext(k: NewKind) []const u16 {
        return switch (k) {
            .zip => L(".zip"),
            .tar => L(".tar"),
            .tar_gz => L(".tar.gz"),
            .sevenz => L(".7z"),
        };
    }
};

pub const WM_ZIP_DONE = win32.WM_APP + 11;

const Job = struct {
    gpa: std.mem.Allocator,
    hwnd: win32.HWND,
    arena: std.heap.ArenaAllocator,
    srcs: []const []const u16,
    dest: [:0]const u16,
    /// 目标所在的文件夹和 zip 的文件名（完成后刷新、选中它）
    dir: []const u16,
    name: []const u16,
    kind: NewKind = .zip,
    stats: zipcreate.Stats = .{},
    err: ?anyerror = null,
    ms: f64 = 0,

    fn run(j: *Job) void {
        const t0 = App.qpc();
        const threads = @min(16, std.Thread.getCpuCount() catch 4);
        const r = switch (j.kind) {
            .zip => zipcreate.create(j.gpa, j.srcs, j.dest, .{ .threads = threads }, &j.stats),
            .tar => tarcreate.create(j.gpa, j.srcs, j.dest, .{ .format = .tar, .threads = threads }, &j.stats),
            .tar_gz => tarcreate.create(j.gpa, j.srcs, j.dest, .{ .format = .tar_gz, .threads = threads }, &j.stats),
            .sevenz => sevenzipcreate.create(j.gpa, j.srcs, j.dest, .{ .threads = threads }, &j.stats),
        };
        r catch |e| {
            j.err = e;
        };
        j.ms = @as(f64, @floatFromInt(App.nsSince(t0))) / std.time.ns_per_ms;
        if (!win32.PostMessageW(j.hwnd, WM_ZIP_DONE, 0, @bitCast(@intFromPtr(j))).toBool()) j.destroy();
    }

    fn destroy(j: *Job) void {
        var a = j.arena;
        a.deinit();
        j.gpa.destroy(j);
    }
};

/// “压缩为 ZIP / TAR / TAR.GZ 文件”：把选中项压成当前文件夹里的 `<焦点项的名字>.zip`（重名时加“ (2)”），
/// 后台多线程压缩，完成后选中新的压缩包。
pub fn compressSelection(self: *App, kind: NewKind) void {
    if (self.path.items.len == 0 or active(self) or @import("binview.zig").active(self) or @import("netview.zig").active(self)) return self.setNotice("这里的项目没法压缩", .{}, true);
    if (self.selected.count() == 0) return;
    const gpa = self.gpa;
    const job = gpa.create(Job) catch return;
    job.* = .{ .gpa = gpa, .hwnd = self.hwnd, .arena = .init(gpa), .srcs = &.{}, .dest = undefined, .dir = &.{}, .name = &.{}, .kind = kind };
    const a = job.arena.allocator();
    const ok = blk: {
        var srcs: std.ArrayList([]const u16) = .empty;
        var buf: [core.path.max_len + 1]u16 = undefined;
        var it = self.selected.iterator(.{});
        while (it.next()) |i| {
            const p = self.fullPathZ(&buf, @intCast(i)) orelse continue;
            srcs.append(a, a.dupe(u16, p) catch break :blk false) catch break :blk false;
        }
        if (srcs.items.len == 0) break :blk false;
        job.srcs = srcs.items;
        // 名字：焦点项（不在选择里就用第一个）去掉扩展名
        const fidx: u32 = if (self.focus) |row| self.list.order.items[row] else 0;
        const base_idx: u32 = if (self.selected.isSet(fidx)) fidx else @intCast(self.selected.findFirstSet().?);
        var base = self.list.baseName(base_idx);
        if (!self.list.items.items(.attrs)[base_idx].DIRECTORY) {
            const ext = core.entries.extension(base);
            if (ext.len > 0) base = base[0 .. base.len - ext.len - 1];
        }
        job.dir = a.dupe(u16, self.path.items) catch break :blk false;
        var k: u32 = 1;
        while (k < 1000) : (k += 1) {
            var nb: std.ArrayList(u16) = .empty;
            nb.appendSlice(a, base) catch break :blk false;
            if (k > 1) {
                var tmp: [16]u8 = undefined;
                const sfx = std.fmt.bufPrint(&tmp, " ({d})", .{k}) catch unreachable;
                for (sfx) |c| nb.append(a, c) catch break :blk false;
            }
            nb.appendSlice(a, kind.ext()) catch break :blk false;
            const full = core.path.join(buf[0..core.path.max_len], self.path.items, nb.items) catch break :blk false;
            buf[full.len] = 0;
            if (win32.GetFileAttributesW(buf[0..full.len :0]) != win32.INVALID_FILE_ATTRIBUTES) continue;
            job.dest = a.dupeSentinel(u16, full, 0) catch break :blk false;
            job.name = nb.items;
            break :blk true;
        }
        break :blk false;
    };
    if (!ok) {
        job.destroy();
        return self.setNotice("无法压缩", .{}, true);
    }
    const t = std.Thread.spawn(.{ .stack_size = 1024 * 1024 }, Job.run, .{job}) catch {
        job.destroy();
        return self.setNotice("无法压缩", .{}, true);
    };
    t.detach();
    self.setNotice("正在压缩为“{f}”…", .{std.unicode.fmtUtf16Le(job.name)}, false);
}

pub fn onCompressDone(self: *App, j: *Job) void {
    defer j.destroy();
    if (j.err) |e| return self.setNotice("压缩失败：{t}", .{e}, true);
    const files = j.stats.files.load(.monotonic);
    const in = j.stats.bytes_in.load(.monotonic);
    const out = j.stats.bytes_out.load(.monotonic);
    const failed = j.stats.failed.load(.monotonic);
    if (std.ascii.eqlIgnoreCase(std.mem.sliceAsBytes(self.path.items), std.mem.sliceAsBytes(j.dir))) {
        self.keepOnly(j.name, false);
        self.reloadSilent();
    }
    const pct: f64 = if (in == 0) 100 else @as(f64, @floatFromInt(out)) * 100 / @as(f64, @floatFromInt(in));
    if (failed > 0) {
        const what: []const u8 = if (j.kind == .zip) i18n.t("没放进去") else i18n.t("内容不完整");
        self.setNotice("已压缩 {d} 个文件（{d} 个读不了，{s}），用时 {d:.0} ms", .{ files, failed, what, j.ms }, true);
    } else {
        self.setNotice("已压缩 {d} 个文件，压缩后是原来的 {d:.0}%，用时 {d:.0} ms", .{ files, pct, j.ms }, false);
    }
}

pub fn readOnly(self: *App) void {
    self.setNotice("压缩包是只读的：请先解压再修改", .{}, false);
}

// ---- 右键菜单

const cmd_open = 1;
const cmd_extract_sel = 2;
const cmd_extract_all = 3;
const cmd_copy_path = 4;
const cmd_refresh = 5;

pub fn contextMenu(self: *App, pt: win32.POINT, on_selection: bool) void {
    const menu = win32.CreatePopupMenu() orelse return;
    defer _ = win32.DestroyMenu(menu);
    const z = self.zip orelse return;
    const base = z.path[(std.mem.lastIndexOfScalar(u16, z.path, '\\') orelse 0) + 1 .. z.path.len - (core.filetype.archiveExtLen(z.path) orelse 4)];
    var label: [300:0]u16 = undefined;
    const pre = i18n.T("解压到“");
    const post = i18n.T("”(&X)");
    const bl = @min(base.len, 200);
    @memcpy(label[0..pre.len], pre);
    @memcpy(label[pre.len..][0..bl], base[0..bl]);
    @memcpy(label[pre.len + bl ..][0..post.len], post);
    label[pre.len + bl + post.len] = 0;
    const lz = label[0 .. pre.len + bl + post.len :0];
    if (on_selection and self.selected.count() > 0) {
        _ = win32.AppendMenuW(menu, win32.MF_STRING, cmd_open, i18n.T("打开(&O)"));
        _ = win32.AppendMenuW(menu, win32.MF_SEPARATOR, 0, null);
        _ = win32.AppendMenuW(menu, win32.MF_STRING, cmd_extract_sel, lz);
        _ = win32.AppendMenuW(menu, win32.MF_STRING, cmd_copy_path, i18n.T("复制路径(&A)"));
    } else {
        _ = win32.AppendMenuW(menu, win32.MF_STRING, cmd_extract_all, i18n.T("全部解压(&T)"));
        _ = win32.AppendMenuW(menu, win32.MF_SEPARATOR, 0, null);
        _ = win32.AppendMenuW(menu, win32.MF_STRING, cmd_refresh, i18n.T("刷新(&E)"));
    }
    const cmd = win32.TrackPopupMenuEx(menu, win32.TPM_RETURNCMD | win32.TPM_RIGHTBUTTON, pt.x, pt.y, self.hwnd, null);
    switch (cmd) {
        cmd_open => self.openFocused(),
        cmd_extract_sel => extractHere(self, true),
        cmd_extract_all => extractHere(self, false),
        cmd_copy_path => self.runCommand(.copy_path),
        cmd_refresh => self.refresh() catch |e| self.report(e),
        else => {},
    }
}
