//! 列标题的筛选下拉：详细信息视图里鼠标移到列标题上，右边出现一个小箭头，点开列出这一列的各组
//! （和“分组依据”同一套分法：名称按首字母、日期按今天 / 昨天 / 本周……、大小按系统的档位、类型按类型名、
//! 属性列按不同的值），勾上哪几组就只显示哪几组。资源管理器的列标题也是这样筛选的。
//!
//! 记的是勾上的组的名字（不是组号：类型、属性值的组号随文件夹内容变）。换文件夹就清掉。
//! 一次只按一列筛：在另一列勾选会换成那一列。排序之后、分组之前从显示顺序里去掉不要的项，
//! 被筛掉的项同时取消选中。

const std = @import("std");
const core = @import("core");
const App = @import("App.zig");
const d2d = @import("../platform/win/d2d.zig");
const win32 = @import("../platform/win/win32.zig");
const columns = @import("columns.zig");
const groupview = @import("groupview.zig");

const L = std.unicode.utf8ToUtf16LeStringLiteral;
const Key = core.groups.Key;

/// 下拉箭头占列标题右边多宽（DIP）
pub const drop_w: f32 = 22;
const glyph_chevron_down: u16 = 0xE70D;
const glyph_filter: u16 = 0xE71C; // Segoe Fluent Icons / MDL2 的 Filter

pub const State = struct {
    key: Key = .none,
    /// 勾上的组名（自己的内存）
    labels: std.ArrayList([]u16) = .empty,

    pub fn active(s: *const State) bool {
        return s.key != .none and s.labels.items.len > 0;
    }

    pub fn clear(s: *State, gpa: std.mem.Allocator) void {
        for (s.labels.items) |l| gpa.free(l);
        s.labels.clearRetainingCapacity();
        s.key = .none;
    }

    pub fn deinit(s: *State, gpa: std.mem.Allocator) void {
        s.clear(gpa);
        s.labels.deinit(gpa);
    }

    fn find(s: *const State, label: []const u16) ?usize {
        for (s.labels.items, 0..) |l, i| if (std.mem.eql(u16, l, label)) return i;
        return null;
    }

    /// 勾上 / 取消一组；换了列就先清掉原来的。
    fn toggle(s: *State, gpa: std.mem.Allocator, key: Key, label: []const u16) void {
        if (s.key != key) s.clear(gpa);
        s.key = key;
        if (s.find(label)) |i| {
            gpa.free(s.labels.orderedRemove(i));
        } else {
            const d = gpa.dupe(u16, label) catch return;
            s.labels.append(gpa, d) catch gpa.free(d);
        }
        if (s.labels.items.len == 0) s.key = .none;
    }
};

/// 第 `col` 个列标题（0 = 名称）能按什么筛。
pub fn keyOf(self: *const App, col: u8) ?Key {
    if (col == 0) return .name;
    if (col > self.columns.n) return null;
    return switch (self.columns.cols[col - 1].kind) {
        .modified => .modified,
        .type => .type,
        .size => .size,
        .created => .created,
        .accessed => .accessed,
        .dimensions => .dimensions,
        .duration => .duration,
        .authors => .authors,
        .title => .title,
        .tags => .tags,
        else => null,
    };
}

/// 这一页能不能筛（此电脑、回收站、压缩包、搜索结果这些不筛）。
pub fn allowed(self: *const App) bool {
    return self.view == .details and self.path.items.len > 0 and !self.flatView();
}

/// 鼠标在列标题 `col` 的下拉箭头上（`right` 是这个标题的右边）。
pub fn dropHit(self: *const App, col: u8, x: f32, right: f32) bool {
    if (!allowed(self) or keyOf(self, col) == null) return false;
    return x >= right - drop_w and x < right;
}

/// 画下拉箭头：悬停在这个标题上时显示箭头；按这一列筛着的时候一直显示筛选图标。
pub fn paintDrop(self: *App, p: App.Painter, col: u8, cell: d2d.RectF, hot_header: bool, hot_drop: bool) void {
    if (!allowed(self)) return;
    const key = keyOf(self, col) orelse return;
    const on = self.col_filter.active() and self.col_filter.key == key;
    if (!on and !hot_header and !hot_drop) return;
    const r: d2d.RectF = .{ .left = cell.right - drop_w, .top = cell.top, .right = cell.right, .bottom = cell.bottom };
    if (hot_drop) p.fillRound(r, App.corner, self.pal.hover);
    const color = if (on) self.pal.accent else self.pal.text2;
    if (self.gfx.icon_small) |f| {
        const g = [1]u16{if (on) glyph_filter else glyph_chevron_down};
        p.text(&g, f, r, color);
    } else p.text(if (on) L("✓") else L("▾"), self.gfx.text, r, color);
}

/// 显示顺序里所有该显示的项（筛选之前的）。
fn allRows(self: *App) ?[]u32 {
    const vis = core.entries.getVisibility();
    const attrs = self.list.items.items(.attrs);
    var out: std.ArrayList(u32) = .empty;
    out.ensureTotalCapacity(self.gpa, attrs.len) catch return null;
    for (attrs, 0..) |a, i| if (vis.shows(a)) out.appendAssumeCapacity(@intCast(i));
    return out.toOwnedSlice(self.gpa) catch {
        out.deinit(self.gpa);
        return null;
    };
}

/// 排序之后、分组之前调：去掉没勾上的组里的项。
pub fn apply(self: *App) void {
    const s = &self.col_filter;
    if (!s.active() or !allowed(self)) return;
    const order = &self.list.order;
    if (order.items.len == 0) return;
    const gpa = self.gpa;
    const ranks = gpa.alloc(u16, order.items.len) catch return;
    defer gpa.free(ranks);
    const n = groupview.rankItems(self, s.key, order.items, ranks) orelse return;
    // 每个组号要不要：拿这一组里第一项取组名
    const keep = gpa.alloc(enum(u8) { unknown, yes, no }, n) catch return;
    defer gpa.free(keep);
    @memset(keep, .unknown);
    var buf: [40]u16 = undefined;
    for (order.items, ranks) |idx, r| {
        if (keep[r] != .unknown) continue;
        keep[r] = if (s.find(groupview.rankLabel(self, s.key, r, idx, &buf)) != null) .yes else .no;
    }
    var w: usize = 0;
    for (order.items, ranks) |idx, r| {
        if (keep[r] == .yes) {
            order.items[w] = idx;
            w += 1;
        } else if (idx < self.selected.bit_length) self.selected.unset(idx);
    }
    order.shrinkRetainingCapacity(w);
}

/// 点了列标题 `col` 的下拉箭头：弹出这一列的各组，勾选 / 取消一组。`pt` 是屏幕坐标。
pub fn showMenu(self: *App, col: u8, pt: win32.POINT) void {
    const key = keyOf(self, col) orelse return;
    const gpa = self.gpa;
    const rows = allRows(self) orelse return;
    defer gpa.free(rows);
    const ranks = gpa.alloc(u16, rows.len) catch return;
    defer gpa.free(ranks);
    const n = if (rows.len == 0) 0 else groupview.rankItems(self, key, rows, ranks) orelse return;
    // 每组的第一项和个数
    const first = gpa.alloc(u32, n) catch return;
    defer gpa.free(first);
    const count = gpa.alloc(u32, n) catch return;
    defer gpa.free(count);
    @memset(count, 0);
    for (rows, ranks) |idx, r| {
        if (count[r] == 0) first[r] = idx;
        count[r] += 1;
    }
    const menu = win32.CreatePopupMenu() orelse return;
    defer _ = win32.DestroyMenu(menu);
    const filtering_this = self.col_filter.active() and self.col_filter.key == key;
    var buf: [40]u16 = undefined;
    var items: usize = 0;
    for (0..n) |r| {
        if (count[r] == 0) continue;
        const label = groupview.rankLabel(self, key, @intCast(r), first[r], &buf);
        var z: [64:0]u16 = @splat(0);
        const t = menuText(&z, label, count[r]);
        const on = filtering_this and self.col_filter.find(label) != null;
        _ = win32.AppendMenuW(menu, win32.MF_STRING | @as(u32, if (on) win32.MF_CHECKED else 0), 1 + r, t);
        items += 1;
    }
    if (self.col_filter.active()) {
        if (items > 0) _ = win32.AppendMenuW(menu, win32.MF_SEPARATOR, 0, null);
        _ = win32.AppendMenuW(menu, win32.MF_STRING, 0xFFFF, L("清除筛选"));
    }
    if (items == 0 and !self.col_filter.active()) return;
    const cmd = win32.TrackPopupMenuEx(menu, win32.TPM_RETURNCMD | win32.TPM_RIGHTBUTTON, pt.x, pt.y, self.hwnd, null);
    if (cmd == 0) return;
    if (cmd == 0xFFFF) {
        self.col_filter.clear(gpa);
    } else {
        const r: usize = @intCast(cmd - 1);
        if (r >= n or count[r] == 0) return;
        const label = groupview.rankLabel(self, key, @intCast(r), first[r], &buf);
        self.col_filter.toggle(gpa, key, label);
    }
    self.resort();
    self.invalidate();
}

/// 菜单项文字：“组名 (个数)”，以 0 结尾。
fn menuText(z: *[64:0]u16, label: []const u16, n: u32) [*:0]const u16 {
    var tail: [16]u8 = undefined;
    const t = std.fmt.bufPrint(&tail, " ({d})", .{n}) catch "";
    const m = @min(label.len, z.len - t.len);
    @memcpy(z[0..m], label[0..m]);
    for (t, 0..) |c, i| z[m + i] = c;
    z[m + t.len] = 0;
    return z;
}

test "菜单项文字" {
    var z: [64:0]u16 = @splat(0);
    const t = menuText(&z, L("今天"), 12);
    try std.testing.expectEqualSlices(u16, L("今天 (12)"), std.mem.sliceTo(t, 0));
}

test "勾选和换列" {
    const gpa = std.testing.allocator;
    var s: State = .{};
    defer s.deinit(gpa);
    s.toggle(gpa, .type, L("文本文档"));
    s.toggle(gpa, .type, L("PNG 文件"));
    try std.testing.expect(s.active());
    try std.testing.expectEqual(@as(usize, 2), s.labels.items.len);
    s.toggle(gpa, .type, L("文本文档"));
    try std.testing.expectEqual(@as(usize, 1), s.labels.items.len);
    s.toggle(gpa, .size, L("小"));
    try std.testing.expectEqual(Key.size, s.key);
    try std.testing.expectEqual(@as(usize, 1), s.labels.items.len);
    s.toggle(gpa, .size, L("小"));
    try std.testing.expect(!s.active());
}
