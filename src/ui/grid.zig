//! 图标视图（超大 / 大 / 中等 / 小图标、列表、平铺、内容），和资源管理器的 Ctrl+Shift+1 / 2 / 3 / 4 / 5 / 7 / 8 对应。
//!
//! 同一份条目列表，只是排成网格：中等以上每格一个图标或缩略图，下面最多两行文件名；
//! 小图标和平铺是“横排”的格子：图标在左，文字在右（平铺再多两行：类型、大小）。
//! 列表视图和小图标一样的格子，但按列排：从上往下排满一列再排下一列，横向滚动（滚动条在下面）。
//! 内容视图一行一项、占满整个宽度：左边图标、名称和类型，右边修改日期和大小，行之间有分隔线。
//! 图标和缩略图来自第二个 icons.Cache（像素尺寸跟着视图走）：
//!   * 有缩略图处理程序的类型（图片、视频、PDF……）用 IShellItemImageFactory 只取缩略图；
//!     同一扩展名接连几个都取不到（比如 .txt）就不再为它取，直接画图标；
//!   * 其余用系统超大 / 巨型图标（按扩展名缓存，和详细信息视图一样）。
//! 都还没取到时先画小号的矢量占位。

const std = @import("std");
const core = @import("core");
const i18n = core.i18n;
const d2d = @import("../platform/win/d2d.zig");
const App = @import("App.zig");
const theme = @import("theme.zig");
const typename = @import("typename.zig");
const groupview = @import("groupview.zig");
const drivesview = @import("drivesview.zig");
const devview = @import("devview.zig");
const volinfo = @import("../platform/win/volinfo.zig");

const L = std.unicode.utf8ToUtf16LeStringLiteral;

pub const View = enum(u8) {
    details,
    small,
    medium,
    large,
    xlarge,
    tiles,
    content,
    list,

    pub fn label(v: View) []const u8 {
        return switch (v) {
            .details => i18n.t("详细信息"),
            .small => i18n.t("小图标"),
            .medium => i18n.t("中等图标"),
            .large => i18n.t("大图标"),
            .xlarge => i18n.t("超大图标"),
            .tiles => i18n.t("平铺"),
            .content => i18n.t("内容"),
            .list => i18n.t("列表"),
        };
    }
};

pub const Cell = struct { w: f32, h: f32, icon: f32, horiz: bool = false };

const top_pad: f32 = 6;
const text_gap: f32 = 4;
const text_h: f32 = 34;
const side: f32 = 12;

const small_text_x: f32 = 6 + 16 + 6;
const tile_line: f32 = 18;

pub fn cell(v: View) Cell {
    switch (v) {
        .small => return .{ .w = 240, .h = 26, .icon = 16, .horiz = true },
        .tiles => return .{ .w = 300, .h = 68, .icon = 48, .horiz = true },
        // 宽度跟着窗口走（cellOf 里填）
        .content => return .{ .w = 0, .h = 58, .icon = 32, .horiz = true },
        .list => return .{ .w = list_col_w, .h = 24, .icon = 16, .horiz = true },
        else => {},
    }
    const icon: f32, const w: f32 = switch (v) {
        .details, .medium, .small, .tiles, .content, .list => .{ 48, 100 },
        .large => .{ 96, 136 },
        .xlarge => .{ 256, 284 },
    };
    return .{ .w = w, .h = top_pad + icon + text_gap + text_h + 6, .icon = icon };
}

pub fn isGrid(self: *const App) bool {
    return self.view != .details;
}

fn textX(c: Cell) f32 {
    return if (c.icon <= 16) small_text_x else 8 + c.icon + 10;
}

pub fn left(self: *const App) f32 {
    return self.listLeft() + side;
}

/// 当前视图的格子（内容视图的宽度 = 整个可用宽度）。
pub fn cellOf(self: *const App) Cell {
    var c = cell(self.view);
    if (self.view == .content) c.w = @max(200, self.contentRight() - left(self) - 4);
    return c;
}

/// 列表视图一列的宽度。
const list_col_w: f32 = 260;
/// 列表视图下面留给横向滚动条的高度。
pub const hbar_h: f32 = 12;

/// 按列排、横向滚动（列表视图）。
pub fn horizontal(self: *const App) bool {
    return self.view == .list;
}

/// 列表视图一列放几个。
pub fn perCol(self: *const App) u32 {
    const h = cell(.list).h;
    return @max(1, @as(u32, @intFromFloat(@max(0, @floor((self.listHeight() - hbar_h) / h)))));
}

/// 横向滚动时可见的宽度（滚动条按它算）。
pub fn viewWidth(self: *const App) f32 {
    return @max(0, self.contentRight() - left(self));
}

pub fn cols(self: *const App) u32 {
    if (self.view == .content) return 1;
    const c = cell(self.view);
    const usable = self.contentRight() - left(self) - 4;
    return @max(1, @as(u32, @intFromFloat(@max(0, @floor(usable / c.w)))));
}

/// 第 `row`（显示顺序）个格子的位置（已减去滚动）。
pub fn cellRect(self: *const App, row: u32) d2d.RectF {
    const c = cellOf(self);
    if (groupview.active(self)) return rectAt(self, groupview.rowPos(self, row));
    if (horizontal(self)) {
        const k = perCol(self);
        const x = left(self) + @as(f32, @floatFromInt(row / k)) * c.w - self.scroll;
        const y = self.listTop() + @as(f32, @floatFromInt(row % k)) * c.h;
        return .{ .left = x, .top = y, .right = x + c.w, .bottom = y + c.h };
    }
    const n = cols(self);
    const x = left(self) + @as(f32, @floatFromInt(row % n)) * c.w;
    const y = self.listTop() + @as(f32, @floatFromInt(row / n)) * c.h - self.scroll;
    return .{ .left = x, .top = y, .right = x + c.w, .bottom = y + c.h };
}

fn rectAt(self: *const App, pos: groupview.Pos) d2d.RectF {
    const c = cellOf(self);
    const x = left(self) + @as(f32, @floatFromInt(pos.col)) * c.w;
    const y = self.listTop() + pos.y - self.scroll;
    return .{ .left = x, .top = y, .right = x + c.w, .bottom = y + c.h };
}

/// “项目复选框”在格子里的位置：格子左上角（小图标 / 列表这种矮的格子竖直居中，盖在图标上）。
pub fn checkRect(self: *const App, r: d2d.RectF) d2d.RectF {
    _ = self;
    const sz = App.check_size;
    const top = if (r.bottom - r.top < 2 * sz + 4) r.top + (r.bottom - r.top - sz) / 2 else r.top + 5;
    return .{ .left = r.left + 5, .top = top, .right = r.left + 5 + sz, .bottom = top + sz };
}

/// 文件名那一块（重命名编辑框放在这里）。
pub fn nameRect(self: *const App, row: u32) d2d.RectF {
    const r = cellRect(self, row);
    const c = cellOf(self);
    if (c.horiz) {
        const tx = r.left + textX(c);
        const t = switch (self.view) {
            .tiles => r.top + (c.h - 3 * tile_line) / 2 - 2,
            .content => r.top + (c.h - 2 * tile_line) / 2 - 2,
            else => r.top + (c.h - 22) / 2,
        };
        const right = if (self.view == .content) contentSplit(r) - 8 else r.right - 4;
        return .{ .left = tx - 4, .top = t, .right = right, .bottom = t + 22 };
    }
    const t = r.top + top_pad + c.icon + text_gap;
    return .{ .left = r.left + 4, .top = t, .right = r.right - 4, .bottom = t + 22 };
}

pub fn hit(self: *const App, x: f32, y: f32) App.Hit {
    const c = cellOf(self);
    const n = cols(self);
    const lx = x - left(self);
    if (lx < 0) return .list_blank;
    if (horizontal(self)) {
        const k = perCol(self);
        const ly = y - self.listTop();
        if (ly < 0) return .list_blank;
        const r: u32 = @intFromFloat(@floor(ly / c.h));
        if (r >= k) return .list_blank;
        const col: u32 = @intFromFloat(@floor((lx + self.scroll) / c.w));
        const row = col * k + r;
        if (row >= self.list.order.items.len) return .list_blank;
        const cr = cellRect(self, row);
        // 列表视图：只有图标和名字那一截算点中（和资源管理器一样，名字后面的空白是空白处）
        if (x < cr.left + 2 or x > cr.right - 2) return .list_blank;
        return .{ .row = row };
    }
    const col: u32 = @intFromFloat(@floor(lx / c.w));
    if (col >= n) return .list_blank;
    const line: u32 = @intFromFloat(@max(0, @floor((y - self.listTop() + self.scroll) / c.h)));
    const row = line * n + col;
    if (row >= self.list.order.items.len) return .list_blank;
    // 格子之间的空白不算（和资源管理器一样，点空白处取消选择）
    const r = cellRect(self, row);
    if (x < r.left + 2 or x > r.right - 2 or y < r.top + 2 or y > r.bottom - 2) return .list_blank;
    return .{ .row = row };
}

/// 分组时点在某一排上（这一排是 first..end）：看落在哪个格子里。
pub fn hitLine(self: *const App, x: f32, y: f32, first: u32, end: u32) App.Hit {
    const c = cellOf(self);
    const lx = x - left(self);
    if (lx < 0) return .list_blank;
    const col: u32 = @intFromFloat(@floor(lx / c.w));
    const row = first + col;
    if (col >= cols(self) or row >= end) return .list_blank;
    const r = cellRect(self, row);
    if (x < r.left + 2 or x > r.right - 2 or y < r.top + 2 or y > r.bottom - 2) return .list_blank;
    return .{ .row = row };
}

pub fn paint(self: *App, p: App.Painter, h: App.Hit) void {
    const c = cellOf(self);
    const n = cols(self);
    const total: u32 = @intCast(self.list.order.items.len);
    const first_line: u32 = @intFromFloat(@max(0, @floor(self.scroll / c.h)));
    const lines: u32 = @intFromFloat(@ceil(self.listHeight() / c.h) + 1);
    const first = first_line * n;
    const last = @min(total, (first_line + lines) * n);
    var ctx: Cells = .{ .self = self, .p = p, .h = h, .attrs = self.list.items.items(.attrs), .drives_view = drivesview.active(self), .scale = self.dpi / 96.0 };
    if (groupview.active(self)) return groupview.paint(self, p, h, &ctx, Cells.atPos);
    if (horizontal(self)) {
        const k = perCol(self);
        const first_col: u32 = @intFromFloat(@max(0, @floor(self.scroll / c.w)));
        const ncol: u32 = @intFromFloat(@ceil(viewWidth(self) / c.w) + 1);
        var row = first_col * k;
        const end = @min(total, (first_col + ncol) * k);
        while (row < end) : (row += 1) ctx.draw(row, cellRect(self, row));
        return;
    }

    var row = first;
    while (row < last) : (row += 1) ctx.draw(row, cellRect(self, row));
}

const Cells = struct {
    self: *App,
    p: App.Painter,
    h: App.Hit,
    attrs: []const core.entries.Attributes,
    drives_view: bool,
    scale: f32,
    ebuf: [core.filetype.icon_ext_max]u16 = undefined,

    fn atPos(ctx: *Cells, row: u32, pos: groupview.Pos) void {
        ctx.draw(row, rectAt(ctx.self, pos));
    }

    fn draw(ctx: *Cells, row: u32, r: d2d.RectF) void {
        const self = ctx.self;
        const p = ctx.p;
        const h = ctx.h;
        const pal = self.pal;
        const c = cellOf(self);
        const attrs = ctx.attrs;
        const drives_view = ctx.drives_view;
        const scale = ctx.scale;
        const ebuf = &ctx.ebuf;
        const idx = self.list.order.items[row];
        const a = attrs[idx];
        const name = self.list.baseName(idx);
        const selected = self.selected.isSet(idx);
        const is_focus = self.focus == row;
        const hovered = h == .row and h.row == row;

        const bg = App.insetRect(r, 2);
        if (selected) {
            p.fillRound(bg, App.corner, if (!self.focused) pal.sel_inactive else if (hovered) pal.sel_hover else pal.sel);
        } else if (hovered) {
            p.fillRound(bg, App.corner, pal.hover);
        }
        if (is_focus and !selected and self.focused and self.kb_cues) p.strokeRound(App.insetRect(bg, 0.5), App.corner, pal.text3, 1);

        defer if (self.view_opts.check_boxes and (selected or hovered)) App.drawCheck(p, pal, checkRect(self, r), selected);
        if (c.horiz) {
            paintHoriz(self, p, c, r, idx, name, a, drives_view, ebuf, scale, hovered and self.view_opts.single_click);
            return;
        }

        // ---- 缩略图 / 图标
        const ix = r.left + (c.w - c.icon) / 2;
        const iy = r.top + top_pad;
        const opacity: f32 = if (a.HIDDEN) 0.5 else 1;
        var drawn = false;
        const ask = self.iconAsk(self.list.name(idx), name, a, drives_view, ebuf);
        if (!drives_view and !a.DIRECTORY and !self.view_opts.icons_only and !devview.active(self) and self.icons_big.thumbWorth(name)) {
            const folder = self.list.folder(idx);
            var dir_buf: [core.path.max_len]u16 = undefined;
            if (dirOf(&dir_buf, self.path.items, folder)) |dir| {
                drawn = self.icons_big.draw(p.rt, self.gfx.target_gen, scale, .{ .kind = .thumb, .id = name, .dir = dir }, ix, iy, opacity);
            }
        }
        if (!drawn) drawn = self.icons_big.draw(p.rt, self.gfx.target_gen, scale, ask, ix, iy, opacity);
        // 第三方覆盖图标（版本控制状态、同步状态）叠在缩略图 / 图标上，和资源管理器一样
        if (drawn) self.icons_big.drawOverlay(p.rt, self.gfx.target_gen, scale, ask, ix, iy, opacity);
        if (!drawn) {
            // 还没取到：在图标框中央画小号矢量占位
            const cx = ix + c.icon / 2 - 8;
            const cy = iy + c.icon / 2;
            if (drives_view) App.drawDriveIcon(p, pal, cx, cy) else if (a.DIRECTORY) App.drawFolderIcon(p, pal, cx, cy) else App.drawFileIcon(p, pal, cx, cy, theme.kindColor(core.filetype.classify(name)));
        }

        // ---- 文件名：居中，最多两行，放不下末尾省略号
        const t = iy + c.icon + text_gap;
        p.text(self.displayName(name, a), self.gfx.grid_text, .{ .left = r.left + 4, .top = t, .right = r.right - 4, .bottom = t + text_h }, self.nameColor(a));
        // 单击打开：悬停时第一行文字下面画下划线（两行的名字只划第一行那么宽）
        if (hovered and self.view_opts.single_click) self.underlineName(p, self.displayName(name, a), self.gfx.grid_text, r.left + 4, r.right - 4, t + 18, self.nameColor(a), true);
    }
};

/// 小图标 / 平铺：图标在左，文字在右。
fn paintHoriz(self: *App, p: App.Painter, c: Cell, r: d2d.RectF, idx: u32, name: []const u16, a: core.entries.Attributes, drives_view: bool, ebuf: *[core.filetype.icon_ext_max]u16, scale: f32, underline: bool) void {
    const pal = self.pal;
    const opacity: f32 = if (a.HIDDEN) 0.5 else 1;
    const ix = r.left + 8;
    const cy = r.top + c.h / 2;
    var drawn = false;
    if (c.icon <= 16) {
        // 小图标和详细信息视图共用 16 DIP 的系统小图标缓存
        drawn = self.drawSystemIcon(p, self.iconAsk(self.list.name(idx), name, a, drives_view, ebuf), ix - 2, cy, opacity);
    } else {
        const iy = cy - c.icon / 2;
        const ask = self.iconAsk(self.list.name(idx), name, a, drives_view, ebuf);
        if (!drives_view and !a.DIRECTORY and !self.view_opts.icons_only and !devview.active(self) and self.icons_big.thumbWorth(name)) {
            var dir_buf: [core.path.max_len]u16 = undefined;
            if (dirOf(&dir_buf, self.path.items, self.list.folder(idx))) |dir| {
                drawn = self.icons_big.draw(p.rt, self.gfx.target_gen, scale, .{ .kind = .thumb, .id = name, .dir = dir }, ix, iy, opacity);
            }
        }
        if (!drawn) drawn = self.icons_big.draw(p.rt, self.gfx.target_gen, scale, ask, ix, iy, opacity);
        if (drawn) self.icons_big.drawOverlay(p.rt, self.gfx.target_gen, scale, ask, ix, iy, opacity);
    }
    if (!drawn) {
        const px = if (c.icon <= 16) ix - 2 else ix + c.icon / 2 - 8;
        if (drives_view) App.drawDriveIcon(p, pal, px, cy) else if (a.DIRECTORY) App.drawFolderIcon(p, pal, px, cy) else App.drawFileIcon(p, pal, px, cy, theme.kindColor(core.filetype.classify(name)));
    }

    const tx = r.left + textX(c);
    const color = self.nameColor(a);
    if (self.view == .content) return paintContent(self, p, c, r, tx, idx, name, a, drives_view);
    if (self.view != .tiles) {
        p.text(self.displayName(name, a), self.gfx.text, .{ .left = tx, .top = r.top, .right = r.right - 6, .bottom = r.bottom }, color);
        if (underline) self.underlineName(p, self.displayName(name, a), self.gfx.text, tx, r.right - 6, (r.top + r.bottom) / 2 + 8.5, color, false);
        return;
    }
    // 平铺：名称 / 类型 / 大小（文件夹和驱动器没有大小这一行）
    var t = r.top + (c.h - 3 * tile_line) / 2;
    p.text(self.displayName(name, a), self.gfx.text, .{ .left = tx, .top = t, .right = r.right - 6, .bottom = t + tile_line }, color);
    if (underline) self.underlineName(p, self.displayName(name, a), self.gfx.text, tx, r.right - 6, t + tile_line / 2 + 8.5, color, false);
    t += tile_line;
    if (drives_view) {
        // 此电脑：容量条和“120 GB 可用，共 476 GB”（还没取到时只写类型）
        if (drivesview.infoOf(self.list.name(idx))) |info| {
            const bar_w = @min(r.right - 6 - tx, 180);
            drivesview.paintBar(p, pal, .{ .left = tx, .top = t + tile_line / 2 - 5, .right = tx + bar_w, .bottom = t + tile_line / 2 + 5 }, info);
            var fb: [64]u16 = undefined;
            p.text(volinfo.freeOfTotal(&fb, info), self.gfx.text, .{ .left = tx, .top = t + tile_line, .right = r.right - 6, .bottom = t + 2 * tile_line }, pal.text2);
            return;
        }
    }
    const type_text = if (drives_view) blk: {
        const nm = self.list.name(idx);
        const root: [4:0]u16 = .{ nm[0], ':', '\\', 0 };
        break :blk typename.driveType(&root);
    } else self.type_names.get(name, a.DIRECTORY);
    p.text(type_text, self.gfx.text, .{ .left = tx, .top = t, .right = r.right - 6, .bottom = t + tile_line }, pal.text2);
    t += tile_line;
    if ((!a.DIRECTORY or self.dirSizeKnown(idx)) and !drives_view) {
        var buf: [40]u16 = undefined;
        p.text(core.format.sizeColumn(&buf, self.list.items.items(.size)[idx]), self.gfx.text, .{ .left = tx, .top = t, .right = r.right - 6, .bottom = t + tile_line }, pal.text2);
    }
}

/// 内容视图里右边那一栏（修改日期、大小）从哪里开始。
fn contentSplit(r: d2d.RectF) f32 {
    return r.left + @max(240, (r.right - r.left) * 0.55);
}

/// 内容视图的文字：左边名称 + 类型（搜索结果是所在文件夹），右边“修改日期：…”“大小：…”。
fn paintContent(self: *App, p: App.Painter, c: Cell, r: d2d.RectF, tx: f32, idx: u32, name: []const u16, a: core.entries.Attributes, drives_view: bool) void {
    const pal = self.pal;
    // 行之间的分隔线（资源管理器内容视图的样子）
    p.hline(r.left + 8, r.right - 8, r.bottom - 0.5, pal.line);
    const split = contentSplit(r);
    const t = r.top + (c.h - 2 * tile_line) / 2;
    p.text(self.displayName(name, a), self.gfx.text, .{ .left = tx, .top = t, .right = split - 8, .bottom = t + tile_line }, self.nameColor(a));
    const sub: []const u16 = if (drives_view) blk: {
        const nm = self.list.name(idx);
        const root: [4:0]u16 = .{ nm[0], ':', '\\', 0 };
        break :blk typename.driveType(&root);
    } else if (self.list.folder(idx).len > 0) self.list.folder(idx) else self.type_names.get(name, a.DIRECTORY);
    p.text(sub, self.gfx.text, .{ .left = tx, .top = t + tile_line, .right = split - 8, .bottom = t + 2 * tile_line }, pal.text2);

    if (drives_view) {
        if (drivesview.infoOf(self.list.name(idx))) |info| {
            var fb: [64]u16 = undefined;
            p.text(volinfo.freeOfTotal(&fb, info), self.gfx.text, .{ .left = split, .top = t, .right = r.right - 8, .bottom = t + tile_line }, pal.text2);
            const bar_w = @min(r.right - 8 - split, 180);
            drivesview.paintBar(p, pal, .{ .left = split, .top = t + tile_line + tile_line / 2 - 5, .right = split + bar_w, .bottom = t + tile_line + tile_line / 2 + 5 }, info);
        }
        return;
    }
    var line = t;
    const mtime = self.list.items.items(.mtime)[idx];
    if (mtime != 0) if (App.localDateTime(mtime)) |dt| {
        var db: [40]u16 = undefined;
        labeled(self, p, .{ .left = split, .top = line, .right = r.right - 8, .bottom = line + tile_line }, i18n.T("修改日期："), core.format.dateTime(&db, dt));
        line += tile_line;
    };
    if (!a.DIRECTORY or self.dirSizeKnown(idx)) {
        var sb: [40]u16 = undefined;
        labeled(self, p, .{ .left = split, .top = line, .right = r.right - 8, .bottom = line + tile_line }, i18n.T("大小："), core.format.sizeHuman(&sb, self.list.items.items(.size)[idx]));
    }
}

/// “修改日期：2026-12-01 14:40”：标签用次要颜色，值用正文颜色。
fn labeled(self: *App, p: App.Painter, r: d2d.RectF, label: []const u16, value: []const u16) void {
    var buf: [80]u16 = undefined;
    const n = @min(label.len + value.len, buf.len);
    @memcpy(buf[0..label.len], label);
    @memcpy(buf[label.len..n], value[0 .. n - label.len]);
    p.text(buf[0..n], self.gfx.text, r, self.pal.text2);
}

/// 条目所在的文件夹：当前文件夹，搜索结果再加上相对路径里的文件夹部分。
fn dirOf(buf: []u16, base: []const u16, sub: []const u16) ?[]const u16 {
    if (sub.len == 0) return base;
    const sep: usize = if (base.len > 0 and base[base.len - 1] == '\\') 0 else 1;
    const len = base.len + sep + sub.len;
    if (len > buf.len) return null;
    @memcpy(buf[0..base.len], base);
    if (sep == 1) buf[base.len] = '\\';
    @memcpy(buf[base.len + sep ..][0..sub.len], sub);
    return buf[0..len];
}

/// 视图切换后：图标缓存换尺寸。
pub fn onViewChanged(self: *App) void {
    if (isGrid(self) and self.view != .small) self.icons_big.setSize(cellOf(self).icon, self.dpi / 96.0);
    self.ensureVisible();
    self.invalidate();
}

pub fn setView(self: *App, v: View) void {
    if (self.view == v) return;
    self.endRename(true);
    // 保持焦点项可见，滚动位置按新布局重算；滚动方向变了（进出列表视图），旧的滚动量没有意义
    const was_h = horizontal(self);
    self.view = v;
    if (horizontal(self) != was_h) self.jumpTo(0);
    self.rememberView();
    onViewChanged(self);
}

/// Ctrl+滚轮：详细信息 ↔ 列表 ↔ 小 ↔ 中 ↔ 大 ↔ 超大（平铺、内容从详细信息那一档开始）。
pub fn zoom(self: *App, bigger: bool) void {
    const order = [_]View{ .details, .list, .small, .medium, .large, .xlarge };
    const cur: i32 = for (order, 0..) |v, i| {
        if (v == self.view) break @intCast(i);
    } else 0;
    const next = std.math.clamp(cur + @as(i32, if (bigger) 1 else -1), 0, order.len - 1);
    setView(self, order[@intCast(next)]);
}
