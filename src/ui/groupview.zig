//! 分组显示（资源管理器的“分组依据”）：按名称 / 修改日期 / 创建日期 / 访问日期 / 类型 / 大小把列表分成几组，
//! 每组上面一条组标题（名字和个数），点组标题选中整组。详细信息和各种图标视图都分组。
//!
//! 排序照旧（`entries.List.sort`），之后用 core/groups.zig 的计数排序把 `order` 按组号稳定重排，
//! 每组记下起止行（App.groups）。布局：组标题高 `header_h`，组内照常一行一行 / 一排一排，
//! 图标视图每组从新的一排开始。组数通常就几个到几十个，位置换算直接顺着组走一遍。
//! 列表在别处被改了（搜索边出结果边追加）而没重新分组时，`active` 为假，按不分组显示。

const std = @import("std");
const core = @import("core");
const i18n = core.i18n;
const App = @import("App.zig");
const d2d = @import("../platform/win/d2d.zig");
const win32 = @import("../platform/win/win32.zig");
const propgroups = @import("../platform/win/propgroups.zig");
const grid = @import("grid.zig");
const propcols = @import("propcols.zig");
const networkview = @import("networkview.zig");
const drivesview = @import("drivesview.zig");

const L = std.unicode.utf8ToUtf16LeStringLiteral;
const groups = core.groups;

pub const Key = groups.Key;
pub const header_h: f32 = 36;

// ---------------------------------------------------------------- 大小档位（问一次系统）

var size_arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
var size_ranges: ?[]const groups.SizeRange = null;

fn sizeRanges() []const groups.SizeRange {
    if (size_ranges) |r| return r;
    const r: []const groups.SizeRange = propgroups.sizeRanges(size_arena.allocator()) orelse &groups.default_size_ranges;
    size_ranges = r;
    return r;
}

/// 时长的档位（System.Media.Duration 的属性描述，下限单位 100 ns）。系统没定义就是空的：按不同的值分组。
var duration_ranges: ?[]const groups.SizeRange = null;

fn durationRanges() []const groups.SizeRange {
    if (duration_ranges) |r| return r;
    const r: []const groups.SizeRange = propgroups.ranges(size_arena.allocator(), &propgroups.PKEY_Media_Duration) orelse &.{};
    duration_ranges = r;
    return r;
}

/// 一周从星期几开始（用户的区域设置；0 = 星期一 … 6 = 星期日）。
fn firstDayOfWeek() u3 {
    var buf: [4]u16 = undefined;
    const LOCALE_IFIRSTDAYOFWEEK = 0x100C; // winnls.h
    if (win32.GetLocaleInfoEx(null, LOCALE_IFIRSTDAYOFWEEK, &buf, buf.len) >= 2) {
        const c = buf[0];
        if (c >= '0' and c <= '6') return @intCast(c - '0');
    }
    return 0;
}

// ---------------------------------------------------------------- 分组

pub fn active(self: *const App) bool {
    if (self.group_by == .none) return false;
    if (self.view == .list) return false; // 列表视图按列排、横向滚动，不分组
    const gs = self.groups.items;
    if (gs.len == 0) return false;
    const last = gs[gs.len - 1];
    return last.start + last.count == self.list.order.items.len;
}

/// 排序之后调：按 `self.group_by` 重新分组（会重排 `order`，调用方负责把焦点按条目换算回来）。
pub fn compute(self: *App) void {
    self.groups.clearRetainingCapacity();
    if (self.group_by == .none or drivesview.active(self)) return;
    const order = self.list.order.items;
    if (order.len == 0) return;
    const gpa = self.gpa;
    const ranks = gpa.alloc(u16, order.len) catch return;
    defer gpa.free(ranks);
    const n_ranks = rankItems(self, self.group_by, order, ranks) orelse return;
    groups.regroup(gpa, order, ranks, n_ranks, &self.groups) catch self.groups.clearRetainingCapacity();
}

/// 按 `key` 给 `order` 里的每一项算组号（`ranks[i]` 对应 `order[i]`），返回组号的个数。
/// 分组和列标题的筛选下拉共用。
pub fn rankItems(self: *App, key: Key, order: []const u32, ranks: []u16) ?usize {
    const gpa = self.gpa;
    const s = self.list.items.slice();
    const attrs = s.items(.attrs);
    var n_ranks: usize = 0;
    switch (key) {
        .none => unreachable,
        .name => {
            n_ranks = groups.name_ranks;
            for (order, ranks) |idx, *r| r.* = groups.nameRank(self.list.baseName(idx));
        },
        .modified, .created, .accessed => {
            n_ranks = groups.date_ranks;
            const clk = win32.searchClock();
            const td = groups.Today.init(clk.now, clk.bias, firstDayOfWeek());
            const mt = switch (key) {
                .created => s.items(.ctime),
                .accessed => s.items(.atime),
                else => s.items(.mtime),
            };
            for (order, ranks) |idx, *r| r.* = @backingInt(td.rank(mt[idx]));
        },
        .size => {
            // 0 = 文件夹，之后是各档
            const rr = sizeRanges();
            n_ranks = rr.len + 1;
            const sz = s.items(.size);
            for (order, ranks) |idx, *r| r.* = if (attrs[idx].DIRECTORY) 0 else 1 + groups.sizeRank(rr, sz[idx]);
        },
        .dimensions, .duration, .authors, .title, .tags, .rating => {
            n_ranks = propRanks(self, key, order, ranks) orelse return null;
        },
        .month => {
            // 每个出现过的年月一组，新的在前
            const clk = win32.searchClock();
            const mt = s.items(.mtime);
            const vals = gpa.alloc(groups.Value, order.len) catch return null;
            defer gpa.free(vals);
            for (order, vals) |idx, *v| v.* = .{ .has = true, .num = std.math.maxInt(u32) - groups.monthOf(mt[idx], clk.bias) };
            n_ranks = (groups.distinctRanks(gpa, vals, ranks) catch return null) orelse return null;
        },
        .section => {
            if (networkview.active(self)) {
                // “网络”：按类别（计算机、媒体设备……）
                n_ranks = std.enums.values(networkview.Kind).len;
                for (order, ranks) |idx, *r| r.* = @backingInt(networkview.kindOf(self, idx));
                return n_ranks;
            }
            // 主文件夹：前 home_quick 项是快速访问的文件夹，接着 home_fav 项是收藏，其余是最近使用的文件
            n_ranks = 3;
            for (order, ranks) |idx, *r| r.* = if (idx < self.home_quick) 0 else if (idx < self.home_quick + self.home_fav) 1 else 2;
        },
        .type => {
            // 类型名（和“类型”列一样）去重后按自然顺序编号；文件夹总是第一组
            var names: std.ArrayList([]const u16) = .empty;
            defer names.deinit(gpa);
            var map: std.HashMapUnmanaged([]const u16, u16, NameCtx, 80) = .empty;
            defer map.deinit(gpa);
            for (order, ranks) |idx, *r| {
                if (attrs[idx].DIRECTORY) {
                    r.* = 0;
                    continue;
                }
                const t = self.type_names.get(self.list.baseName(idx), false);
                const gop = map.getOrPut(gpa, t) catch return null;
                if (!gop.found_existing) {
                    gop.value_ptr.* = @intCast(names.items.len);
                    names.append(gpa, t) catch return null;
                }
                r.* = gop.value_ptr.*;
            }
            // 临时编号 → 按名字排好的编号（+1，给文件夹留 0）
            const perm = gpa.alloc(u16, names.items.len) catch return null;
            defer gpa.free(perm);
            for (perm, 0..) |*p, i| p.* = @intCast(i);
            std.mem.sort(u16, perm, names.items, struct {
                fn lt(ns: [][]const u16, a: u16, b: u16) bool {
                    return core.natural.compare(ns[a], ns[b]) == .lt;
                }
            }.lt);
            const final = gpa.alloc(u16, names.items.len) catch return null;
            defer gpa.free(final);
            for (perm, 0..) |old, new| final[old] = @intCast(new + 1);
            for (order, ranks) |idx, *r| {
                if (!attrs[idx].DIRECTORY) r.* = final[r.*];
            }
            n_ranks = names.items.len + 1;
        },
    }
    return n_ranks;
}

/// 按属性列分组：时长有系统档位就按档位（没时长的归最后的“未指定”），其余每个不同的值一组。
/// 值还没读到的先归“未指定”，读完了 propcols 会重排、重新分组。
fn propRanks(self: *App, key: Key, order: []const u32, ranks: []u16) ?usize {
    const kind = propcols.kindOfGroup(key).?;
    var arena: std.heap.ArenaAllocator = .init(self.gpa);
    defer arena.deinit();
    const vals = propcols.groupVals(self, kind, arena.allocator()) orelse return null;
    if (kind == .duration) {
        const rr = durationRanges();
        if (rr.len > 0) {
            for (order, ranks) |idx, *r| {
                const v = vals[idx];
                r.* = if (v.has) groups.sizeRank(rr, v.num *| 10_000) else @intCast(rr.len);
            }
            return rr.len + 1;
        }
    }
    const by_row = arena.allocator().alloc(groups.Value, order.len) catch return null;
    for (order, by_row) |idx, *v| {
        v.* = vals[idx];
        if (kind == .duration) v.num /= 1000; // 标题只显示到秒：同一秒的归一组
    }
    return groups.distinctRanks(arena.allocator(), by_row, ranks) catch null;
}

const NameCtx = struct {
    pub fn hash(_: NameCtx, k: []const u16) u64 {
        return std.hash.Wyhash.hash(0, std.mem.sliceAsBytes(k));
    }
    pub fn eql(_: NameCtx, a: []const u16, b: []const u16) bool {
        return std.mem.eql(u16, a, b);
    }
};

/// 第 `gi` 组的标题文字（不含个数）。
pub fn label(self: *App, gi: usize, buf: *[40]u16) []const u16 {
    const g = self.groups.items[gi];
    return rankLabel(self, self.group_by, g.rank, self.list.order.items[g.start], buf);
}

/// 组号 `rank` 的名字；`idx` 是这一组里的任一项（类型、属性值的组名字从它取）。
/// 组名。固定的那些（日期段、大小段、“其他”……）表里是中文，英文界面换成英文。
pub fn rankLabel(self: *App, key: Key, rank: u16, idx: u32, buf: *[40]u16) []const u16 {
    return i18n.tr16(rankLabelZh(self, key, rank, idx, buf));
}

fn rankLabelZh(self: *App, key: Key, rank: u16, idx: u32, buf: *[40]u16) []const u16 {
    if (propcols.kindOfGroup(key)) |kind| {
        if (kind == .duration) {
            const rr = durationRanges();
            if (rr.len > 0) return if (rank < rr.len) rr[rank].label else i18n.T("未指定");
        }
        const t = propcols.groupLabel(self, kind, idx, buf);
        return if (t.len == 0) i18n.T("未指定") else t;
    }
    return switch (key) {
        .none => &.{},
        .name => groups.nameLabel(rank, buf[0..8]),
        .modified, .created, .accessed => date_labels[rank],
        .size => if (rank == 0) i18n.T("文件夹") else sizeRanges()[rank - 1].label,
        .type => blk: {
            const a = self.list.items.items(.attrs)[idx];
            break :blk self.type_names.get(self.list.baseName(idx), a.DIRECTORY);
        },
        .section => if (networkview.active(self)) networkview.kindOf(self, idx).label() else switch (rank) {
            0 => i18n.T("快速访问"),
            1 => i18n.T("收藏"),
            else => i18n.T("最近使用的文件"),
        },
        .month => groups.monthLabel(groups.monthOf(self.list.items.items(.mtime)[idx], win32.searchClock().bias), buf),
        .dimensions, .duration, .authors, .title, .tags, .rating => unreachable, // 上面处理了
    };
}

const date_labels = blk: {
    @setEvalBranchQuota(20000);
    const n = groups.date_ranks;
    var out: [n][]const u16 = undefined;
    for (0..n) |i| out[i] = L(@as(groups.DateRank, @fromBackingInt(@intCast(i))).label());
    break :blk out;
};

// ---------------------------------------------------------------- 布局（内容坐标：0 = 列表顶，不含滚动）

/// 一排放几个（详细信息视图 1 个）。
pub fn perLine(self: *const App) u32 {
    return if (self.view == .details) 1 else grid.cols(self);
}

fn lineH(self: *const App) f32 {
    return if (self.view == .details) App.row_height else grid.cellOf(self).h;
}

fn groupLines(g: groups.Group, n: u32) u32 {
    return (g.count + n - 1) / n;
}

pub const Pos = struct { y: f32, col: u32 };

/// 第 `row` 行所在那一排的顶边和列号。
pub fn rowPos(self: *const App, row: u32) Pos {
    const n = perLine(self);
    const lh = lineH(self);
    var y: f32 = 0;
    for (self.groups.items) |g| {
        if (row < g.start + g.count) {
            const local = row - g.start;
            return .{ .y = y + header_h + @as(f32, @floatFromInt(local / n)) * lh, .col = local % n };
        }
        y += header_h + @as(f32, @floatFromInt(groupLines(g, n))) * lh;
    }
    return .{ .y = y, .col = 0 };
}

/// 第 `row` 行在不在它那组的第一排（滚到它时要连组标题一起露出来）。
pub fn inFirstLine(self: *const App, row: u32) bool {
    const n = perLine(self);
    for (self.groups.items) |g| {
        if (row < g.start + g.count) return row - g.start < n;
    }
    return false;
}

/// 第 `gi` 组标题的顶边。
pub fn headerY(self: *const App, gi: usize) f32 {
    const n = perLine(self);
    const lh = lineH(self);
    var y: f32 = 0;
    for (self.groups.items[0..gi]) |g| y += header_h + @as(f32, @floatFromInt(groupLines(g, n))) * lh;
    return y;
}

pub fn contentHeight(self: *const App) f32 {
    return headerY(self, self.groups.items.len);
}

pub const At = union(enum) {
    header: u32,
    /// 落在某一排上：这一排的第一行和（不含的）最后一行
    line: struct { first: u32, end: u32 },
    blank,
};

/// 内容坐标 `cy` 处是什么。
pub fn at(self: *const App, cy: f32) At {
    if (cy < 0) return .blank;
    const n = perLine(self);
    const lh = lineH(self);
    var y: f32 = 0;
    for (self.groups.items, 0..) |g, gi| {
        const h = header_h + @as(f32, @floatFromInt(groupLines(g, n))) * lh;
        if (cy < y + h) {
            if (cy < y + header_h) return .{ .header = @intCast(gi) };
            const line: u32 = @intFromFloat(@floor((cy - y - header_h) / lh));
            const first = g.start + line * n;
            return .{ .line = .{ .first = first, .end = @min(g.start + g.count, first + n) } };
        }
        y += h;
    }
    return .blank;
}

/// 图标视图分组时按 ↑ / ↓：上一排 / 下一排同一列的那一项（那一排短就取最后一项，跨过组标题）。
pub fn verticalTarget(self: *const App, row: u32, down: bool) ?u32 {
    const pos = rowPos(self, row);
    const lh = lineH(self);
    var cy = if (down) pos.y + lh + 1 else pos.y - 1;
    var a = at(self, cy);
    if (a == .header) {
        cy = if (down) cy + header_h else cy - header_h;
        a = at(self, cy);
    }
    return switch (a) {
        .line => |ln| @min(ln.first + pos.col, ln.end - 1),
        else => null,
    };
}

/// 第 `gi` 组的行范围。
pub fn rows(self: *const App, gi: u32) struct { start: u32, end: u32 } {
    const g = self.groups.items[gi];
    return .{ .start = g.start, .end = g.start + g.count };
}

/// 对内容坐标 [cy0, cy1] 范围里每一排的每一行调 `f(ctx, row, pos)`。
pub fn forRows(self: *const App, cy0: f32, cy1: f32, ctx: anytype, comptime f: fn (@TypeOf(ctx), u32, Pos) void) void {
    const n = perLine(self);
    const lh = lineH(self);
    var y: f32 = 0;
    for (self.groups.items) |g| {
        const h = header_h + @as(f32, @floatFromInt(groupLines(g, n))) * lh;
        defer y += h;
        if (y + h <= cy0) continue;
        if (y > cy1) break;
        const body = y + header_h;
        const lo: u32 = if (cy0 > body) @intFromFloat(@floor((cy0 - body) / lh)) else 0;
        if (cy1 < body) continue;
        const hi: u32 = @min(groupLines(g, n), @as(u32, @intFromFloat(@floor((cy1 - body) / lh))) + 1);
        var line = lo;
        while (line < hi) : (line += 1) {
            var c: u32 = 0;
            while (c < n) : (c += 1) {
                const local = line * n + c;
                if (local >= g.count) break;
                f(ctx, g.start + local, .{ .y = body + @as(f32, @floatFromInt(line)) * lh, .col = c });
            }
        }
    }
}

// ---------------------------------------------------------------- 画

/// 画看得见的组标题，并对看得见的每一行调 `row_fn(self, p, row, pos)`。
pub fn paint(self: *App, p: App.Painter, hit: App.Hit, ctx: anytype, comptime row_fn: fn (@TypeOf(ctx), u32, Pos) void) void {
    const pal = self.pal;
    const top = self.listTop();
    const view_top = self.scroll;
    const view_bottom = self.scroll + self.listHeight();
    const n = perLine(self);
    const lh = lineH(self);
    const lx = self.listLeft();
    const right = self.contentRight();
    var y: f32 = 0;
    var buf: [40]u16 = undefined;
    var tbuf: [24]u8 = undefined;
    for (self.groups.items, 0..) |g, gi| {
        const h = header_h + @as(f32, @floatFromInt(groupLines(g, n))) * lh;
        defer y += h;
        if (y + h <= view_top) continue;
        if (y >= view_bottom) break;
        // ---- 组标题：名字 (个数)，后面一条细线；悬停时整条淡淡高亮
        if (y + header_h > view_top) {
            const hy = top + y - self.scroll;
            const r: d2d.RectF = .{ .left = lx + 4, .top = hy + 6, .right = right - 2, .bottom = hy + header_h - 2 };
            if (hit == .group and hit.group == gi) p.fillRound(r, App.corner, pal.hover);
            const name = label(self, gi, &buf);
            const count = std.fmt.bufPrint(&tbuf, " ({d})", .{g.count}) catch "";
            var line_buf: [160]u16 = undefined;
            const nl = @min(name.len, line_buf.len - 20);
            @memcpy(line_buf[0..nl], name[0..nl]);
            for (count, 0..) |c, i| line_buf[nl + i] = c;
            const text = line_buf[0 .. nl + count.len];
            const tw = self.gfx.dw.measure(text, self.gfx.text);
            const tx = lx + 16;
            p.text(text, self.gfx.text, .{ .left = tx, .top = r.top, .right = right - 8, .bottom = r.bottom }, pal.accent);
            const ly = (r.top + r.bottom) / 2;
            if (tx + tw + 12 < right - 12) p.hline(tx + tw + 12, right - 12, ly + 0.5, pal.line);
        }
        // ---- 组里的行
        const body = y + header_h;
        const lo_line: u32 = if (view_top > body) @intFromFloat(@floor((view_top - body) / lh)) else 0;
        const hi_line: u32 = @intFromFloat(@max(0, @ceil((view_bottom - body) / lh)));
        var line = lo_line;
        while (line < @min(hi_line, groupLines(g, n))) : (line += 1) {
            var c: u32 = 0;
            while (c < n) : (c += 1) {
                const local = line * n + c;
                if (local >= g.count) break;
                row_fn(ctx, g.start + local, .{ .y = body + @as(f32, @floatFromInt(line)) * lh, .col = c });
            }
        }
    }
}
