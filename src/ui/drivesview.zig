//! “此电脑”：驱动器显示成“卷标 (C:)”，平铺视图里有容量条和“120 GB 可用，共 476 GB”，
//! 详细信息视图里“修改日期”“大小”两列换成“可用空间”“总大小”（和资源管理器一样）。
//!
//! 卷标和容量在后台线程里取（每个盘一个线程）：断开的网络驱动器、没放盘的光驱可能要等很久，
//! 不能卡住界面。取到之前名字用驱动器类型（“本地磁盘 (C:)”）。结果按代号对上了才用，
//! 期间刷新过就丢掉旧的。所有状态只在界面线程里读写。
//!
//! 列表里驱动器条目的 `size` 放总容量、`mtime` 放可用空间（只在“此电脑”里这样用），
//! 于是按“总大小”“可用空间”排序就是普通的按大小、按修改日期排序。

const std = @import("std");
const core = @import("core");
const i18n = core.i18n;
const win32 = @import("../platform/win/win32.zig");
const volinfo = @import("../platform/win/volinfo.zig");
const d2d = @import("../platform/win/d2d.zig");
const typename = @import("typename.zig");
const App = @import("App.zig");

const L = std.unicode.utf8ToUtf16LeStringLiteral;

pub const WM_VOLINFO = win32.WM_APP + 15;

const Slot = struct {
    info: volinfo.Info = .{},
    known: bool = false,
    name: [48]u16 = undefined,
    name_len: u8 = 0,
};

var slots: [26]Slot = @splat(.{});
var gen: u32 = 0;
/// 没放介质的可移动盘 / 光驱（读卡器没插卡这类）：第 i 位是盘符 'A' + i。
/// 开着“隐藏空的驱动器”（资源管理器默认开）时不列出来。
var empty_mask: u32 = 0;

const Msg = struct { gen: u32, letter: u8, info: ?volinfo.Info };

pub fn active(self: *const App) bool {
    // 在此电脑里全盘搜索时列表里是搜索结果（完整路径），不是驱动器
    return self.path.items.len == 0 and !self.search.active;
}

/// 列表里的条目名是“C:”这种；返回盘符序号 0…25。
fn letterOf(name: []const u16) ?u8 {
    // 设备（手机、相机）也列在此电脑里，名字不是“X:”
    if (name.len != 2 or name[1] != ':') return null;
    const c = name[0] | 0x20;
    if (c < 'a' or c > 'z') return null;
    return @intCast(c - 'a');
}

/// 列好驱动器之后调：名字先用类型，后台去取卷标和容量。
pub fn refresh(self: *App) void {
    gen +%= 1;
    for (0..self.list.len()) |i| {
        const l = letterOf(self.list.name(@intCast(i))) orelse continue;
        const s = &slots[l];
        s.known = false;
        setName(l);
        const t = std.Thread.spawn(.{ .stack_size = 64 * 1024 }, worker, .{ self.hwnd, l, gen }) catch continue;
        t.detach();
    }
}

fn worker(hwnd: win32.HWND, l: u8, g: u32) void {
    const info = volinfo.query('A' + @as(u16, l));
    const m = std.heap.page_allocator.create(Msg) catch return;
    m.* = .{ .gen = g, .letter = l, .info = info };
    if (!win32.PostMessageW(hwnd, WM_VOLINFO, 0, @bitCast(@intFromPtr(m))).toBool()) std.heap.page_allocator.destroy(m);
}

pub fn onMessage(self: *App, lp: win32.LPARAM) void {
    const m: *Msg = @ptrFromInt(@as(usize, @bitCast(lp)));
    defer std.heap.page_allocator.destroy(m);
    if (m.gen != gen) return;
    const s = &slots[m.letter];
    if (m.info) |info| {
        s.info = info;
        s.known = true;
    }
    setName(m.letter);
    const bit = @as(u32, 1) << @intCast(m.letter);
    const was_empty = empty_mask & bit != 0;
    const now_empty = m.info == null and isRemovable(m.letter);
    if (now_empty) empty_mask |= bit else empty_mask &= ~bit;
    if (was_empty != now_empty and active(self) and self.view_opts.hide_empty_drives) {
        self.resort();
        return;
    }
    if (active(self)) {
        const sz = self.list.items.items(.size);
        const mt = self.list.items.items(.mtime);
        for (0..self.list.len()) |i| {
            if (letterOf(self.list.name(@intCast(i))) != m.letter) continue;
            sz[i] = s.info.total;
            mt[i] = @intCast(@min(s.info.free, std.math.maxInt(i64)));
        }
        if (self.sort_key == .size or self.sort_key == .modified) self.resort();
    }
    self.invalidate();
}

/// 导航窗格“此电脑”下面也不列已知是空的盘（看过“此电脑”或展开时查过才知道）。
pub fn hiddenInNav(hide_setting: bool, l: u8) bool {
    return hide_setting and empty_mask & (@as(u32, 1) << @intCast(l)) != 0;
}

fn isRemovable(l: u8) bool {
    const root = [_:0]u16{ 'A' + @as(u16, l), ':', '\\' };
    const t = win32.GetDriveTypeW(&root);
    return t == win32.DRIVE_REMOVABLE or t == win32.DRIVE_CDROM;
}

/// 排序之后调：开着“隐藏空的驱动器”时从显示顺序里去掉没放介质的盘。
pub fn filterEmpty(self: *App) void {
    if (!active(self) or !self.view_opts.hide_empty_drives or empty_mask == 0) return;
    var w: usize = 0;
    for (self.list.order.items) |idx| {
        if (letterOf(self.list.name(idx))) |l| if (empty_mask & (@as(u32, 1) << @intCast(l)) != 0) continue;
        self.list.order.items[w] = idx;
        w += 1;
    }
    self.list.order.shrinkRetainingCapacity(w);
}

/// “卷标 (C:)”；没有卷标（或还没取到）时用驱动器类型。
fn setName(l: u8) void {
    const s = &slots[l];
    const letter: u16 = 'A' + @as(u16, l);
    const root = [_:0]u16{ letter, ':', '\\' };
    const base: []const u16 = if (s.known and s.info.label_len > 0) s.info.labelSlice() else typename.driveType(&root);
    var w: usize = 0;
    for (base) |c| {
        if (w >= s.name.len - 5) break;
        s.name[w] = c;
        w += 1;
    }
    for ([_]u16{ ' ', '(', letter, ':', ')' }) |c| {
        s.name[w] = c;
        w += 1;
    }
    s.name_len = @intCast(w);
}

pub fn displayName(name: []const u16) []const u16 {
    const l = letterOf(name) orelse return name;
    const s = &slots[l];
    if (s.name_len == 0) return name;
    return s.name[0..s.name_len];
}

pub fn infoOf(name: []const u16) ?*const volinfo.Info {
    const l = letterOf(name) orelse return null;
    return if (slots[l].known) &slots[l].info else null;
}

/// 详细信息视图的列名。
pub fn columnLabel(k: @import("columns.zig").Kind) ?[]const u16 {
    return switch (k) {
        .modified => i18n.T("可用空间"),
        .size => i18n.T("总大小"),
        else => null,
    };
}

/// 详细信息视图的格子（“可用空间”“总大小”；日期、属性列空着）。
pub fn cellText(k: @import("columns.zig").Kind, name: []const u16, buf: *[40]u16) []const u16 {
    const info = infoOf(name) orelse return &.{};
    return switch (k) {
        .modified => core.format.sizeColumn(buf, info.free),
        .size => core.format.sizeColumn(buf, info.total),
        else => &.{},
    };
}

/// 容量条：用掉的部分是强调色，超过 90% 变红（资源管理器的做法）。
pub fn paintBar(p: App.Painter, pal: anytype, r: d2d.RectF, info: *const volinfo.Info) void {
    if (info.total == 0) return;
    const used = 1 - @as(f64, @floatFromInt(info.free)) / @as(f64, @floatFromInt(info.total));
    const frac: f32 = @floatCast(std.math.clamp(used, 0, 1));
    p.fillRound(r, 2, pal.press);
    p.strokeRound(r, 2, pal.line, 1);
    if (frac > 0) {
        const fill: d2d.RectF = .{ .left = r.left, .top = r.top, .right = r.left + (r.right - r.left) * frac, .bottom = r.bottom };
        p.fillRound(fill, 2, if (frac > 0.9) pal.err else pal.accent);
    }
}
