//! 详细信息窗格（Alt+Shift+P，和预览窗格占同一块地方，两个只开一个，和资源管理器一样）。
//!
//! 选中一项：上面是缩略图（没有就是大图标，由预览窗格的后台线程去取），下面是名称、类型和
//! 修改日期 / 大小 / 创建日期 / 访问日期 / 属性 / 位置；
//! 选中多项：“已选择 N 个项目”、总大小、修改日期的范围；
//! 什么都没选：当前文件夹的名字和项目数。
//! 文字都取列表里已有的信息，不读盘；只有缩略图在后台取。
//!
//! 和资源管理器一样，标题、作者、标记、分级可以在窗格里直接改：点文字出编辑框（作者、标记用
//! 分号隔开多个），回车或点到外面提交；点星星设分级，再点当前那颗清掉。由属性列的后台线程写
//! （IPropertyStore::SetValue + Commit），写不进去在状态栏说。只有属性系统能打开的文件才有这几行。

const std = @import("std");
const core = @import("core");
const i18n = core.i18n;
const d2d = @import("../platform/win/d2d.zig");
const App = @import("App.zig");
const history = @import("history.zig");
const win32 = @import("../platform/win/win32.zig");
const propcols = @import("propcols.zig");
const columns = @import("columns.zig");
const mediaprops = @import("../platform/win/mediaprops.zig");
const drivesview = @import("drivesview.zig");
const devview = @import("devview.zig");

const L = std.unicode.utf8ToUtf16LeStringLiteral;
const pad: f32 = 16;
const line_h: f32 = 22;
const label_w: f32 = 84;

/// 可以改的几行在哪儿（每次画的时候记下，点击时用）。
pub const Hits = struct {
    idx: ?u32 = null,
    title: ?d2d.RectF = null,
    authors: ?d2d.RectF = null,
    tags: ?d2d.RectF = null,
    /// 第 i 颗星
    stars: [5]d2d.RectF = undefined,
    has_stars: bool = false,
    rating: u32 = 0,
};

/// 正在编辑的是哪一项的哪个属性（edit_kind == .prop 时有效）。
pub const Editing = struct { idx: u32, what: @FieldType(mediaprops.Edit, "what") };

/// 多选时汇总的东西（和状态栏一样：文件夹的大小算好了才算进去）。
pub const Summary = struct {
    count: usize = 0,
    bytes: u64 = 0,
    /// 有文件夹的大小还没算出来（总大小只是已知部分）
    partial: bool = false,
    oldest: i64 = std.math.maxInt(i64),
    newest: i64 = 0,

    pub fn add(s: *Summary, dir: bool, size_known: bool, size: u64, mtime: i64) void {
        s.count += 1;
        if (!dir or size_known) s.bytes += size else s.partial = true;
        if (mtime != 0) {
            s.oldest = @min(s.oldest, mtime);
            s.newest = @max(s.newest, mtime);
        }
    }
};

/// 详细信息窗格要显示缩略图的那一项（只选中一项时）；没有就返回 null。
pub fn target(self: *const App) ?u32 {
    if (drivesview.active(self) or devview.active(self)) return null; // 此电脑；设备上的文件没有路径
    if (self.selected.count() != 1) return null;
    var it = self.selected.iterator(.{});
    return @intCast(it.next() orelse return null);
}

pub fn paint(self: *App, p: App.Painter, r: d2d.RectF, image_box: d2d.RectF, draw_image: anytype) void {
    const pal = self.pal;
    const inner: d2d.RectF = .{ .left = r.left + pad, .top = r.top + pad, .right = r.right - pad, .bottom = r.bottom - pad };
    const attrs = self.list.items.items(.attrs);
    const sizes = self.list.items.items(.size);
    const mtimes = self.list.items.items(.mtime);
    var tb: [40]u16 = undefined;
    const pv = &self.preview;

    self.dp_hits = .{};
    // 窗格太矮放不下（图片 + 十来行属性）时可以用滚轮往下滚，和资源管理器一样；所以这里不按底边截掉行，
    // 只裁到窗格里
    p.rt.pushClip(r);
    defer p.rt.popClip();
    const tgt = target(self);
    if (tgt != pv.dp_for) {
        pv.dp_for = tgt;
        pv.dp_scroll = 0;
    }
    if (tgt) |idx| {
        // 不改 dp_scroll 本身：后台重读属性那一会儿几行暂时不在，内容变矮，读回来后还要回到原来滚到的地方
        const off = @min(pv.dp_scroll, pv.dp_max);
        const shifted: d2d.RectF = .{ .left = image_box.left, .top = image_box.top - off, .right = image_box.right, .bottom = image_box.bottom - off };
        draw_image(self, p, shifted);
        var y = shifted.bottom + 12;
        const a = attrs[idx];
        title(self, p, inner, &y, self.displayName(self.list.baseName(idx), a), self.nameColor(a));
        p.text(self.type_names.get(self.list.baseName(idx), a.DIRECTORY), self.gfx.text, .{ .left = inner.left, .top = y, .right = inner.right, .bottom = y + line_h }, pal.text2);
        y += line_h + 8;
        p.hline(inner.left, inner.right, y - 4, pal.line);
        if (dateOf(&tb, mtimes[idx])) |t| row(self, p, inner, &y, i18n.T("修改日期"), t);
        if (!a.DIRECTORY or self.dirSizeKnown(idx)) {
            var big: [80]u16 = undefined;
            row(self, p, inner, &y, i18n.T("大小"), sizeWithBytes(&big, sizes[idx]));
        }
        if (dateOf(&tb, self.list.items.items(.ctime)[idx])) |t| row(self, p, inner, &y, i18n.T("创建日期"), t);
        if (dateOf(&tb, self.list.items.items(.atime)[idx])) |t| row(self, p, inner, &y, i18n.T("访问日期"), t);
        var ab: [8]u16 = undefined;
        const letters = core.entries.attrLetters(a, &ab);
        if (letters.len > 0) row(self, p, inner, &y, i18n.T("属性"), letters);
        // Shell 属性（尺寸、时长、作者、标题、标记、分级）：后台读，读到了才有这几行
        if (propcols.detail(self, idx)) |pr| {
            const shown = [_]struct { k: columns.Kind, l: []const u16 }{
                .{ .k = .dimensions, .l = i18n.T("尺寸") },
                .{ .k = .duration, .l = i18n.T("时长") },
            };
            for (shown) |kd| {
                const v = propcols.format(pr, kd.k, &tb);
                if (v.len > 0) row(self, p, inner, &y, kd.l, v);
            }
            if (pr.store) {
                self.dp_hits.idx = idx;
                const editable = [_]struct { k: columns.Kind, l: []const u16, empty: []const u16 }{
                    .{ .k = .title, .l = i18n.T("标题"), .empty = i18n.T("添加标题") },
                    .{ .k = .authors, .l = i18n.T("作者"), .empty = i18n.T("添加作者") },
                    .{ .k = .tags, .l = i18n.T("标记"), .empty = i18n.T("添加标记") },
                };
                for (editable) |kd| {
                    const v = propcols.format(pr, kd.k, &tb);
                    const er = editRow(self, p, inner, &y, kd.l, if (v.len > 0) v else kd.empty, v.len == 0);
                    switch (kd.k) {
                        .title => self.dp_hits.title = er,
                        .authors => self.dp_hits.authors = er,
                        else => self.dp_hits.tags = er,
                    }
                }
                stars(self, p, inner, &y, mediaprops.starsOfRating(pr.rating orelse 0));
            } else {
                const kinds = [_]struct { k: columns.Kind, l: []const u16 }{
                    .{ .k = .title, .l = i18n.T("标题") },
                    .{ .k = .authors, .l = i18n.T("作者") },
                    .{ .k = .tags, .l = i18n.T("标记") },
                };
                for (kinds) |kd| {
                    const v = propcols.format(pr, kd.k, &tb);
                    if (v.len > 0) row(self, p, inner, &y, kd.l, v);
                }
            }
        }
        const folder = self.list.folder(idx);
        if (folder.len > 0) row(self, p, inner, &y, i18n.T("位置"), folder);
        // 内容（没滚时）的底边超出窗格多少，就最多能滚多少
        pv.dp_max = @max(0, y + off - inner.bottom);
        return;
    }
    pv.dp_scroll = 0;
    pv.dp_max = 0;

    var y = inner.top;
    const n_sel = self.selected.count();
    if (n_sel == 0) {
        // 没选：当前位置和项目数
        title(self, p, inner, &y, history.label(self.path.items), pal.text);
        var cb: [64]u8 = undefined;
        const s = i18n.bufPrint(&cb, "{d} 个项目", .{self.list.rows()}) catch "";
        text8(self, p, inner, &y, s, pal.text2);
        return;
    }
    var sum: Summary = .{};
    var it = self.selected.iterator(.{});
    while (it.next()) |i| sum.add(attrs[i].DIRECTORY, self.dirSizeKnown(@intCast(i)), sizes[i], mtimes[i]);
    var cb: [64]u8 = undefined;
    const s = i18n.bufPrint(&cb, "已选择 {d} 个项目", .{sum.count}) catch "";
    var tw: [64]u16 = undefined;
    const tl = std.unicode.utf8ToUtf16Le(&tw, s) catch 0;
    title(self, p, inner, &y, tw[0..tl], pal.text);
    y += 8;
    p.hline(inner.left, inner.right, y - 4, pal.line);
    if (sum.newest != 0) {
        var both: [90]u16 = undefined;
        var tb2: [40]u16 = undefined;
        const a1 = dateOf(&tb, sum.oldest) orelse &.{};
        const a2 = dateOf(&tb2, sum.newest) orelse &.{};
        const t = if (std.mem.eql(u16, a1, a2)) a1 else join(&both, a1, L(" – "), a2);
        row(self, p, inner, &y, i18n.T("修改日期"), t);
    }
    if (sum.bytes > 0 or !sum.partial) {
        var big: [80]u16 = undefined;
        const t = sizeWithBytes(&big, sum.bytes);
        row(self, p, inner, &y, i18n.T("大小"), t);
        if (sum.partial) row(self, p, inner, &y, &.{}, i18n.T("（不含还没算出大小的文件夹）"));
    }
}

fn title(self: *App, p: App.Painter, inner: d2d.RectF, y: *f32, s: []const u16, c: d2d.ColorF) void {
    p.text(s, self.gfx.address, .{ .left = inner.left, .top = y.*, .right = inner.right, .bottom = y.* + 26 }, c);
    y.* += 26;
}

fn text8(self: *App, p: App.Painter, inner: d2d.RectF, y: *f32, s: []const u8, c: d2d.ColorF) void {
    var w: [128]u16 = undefined;
    const n = std.unicode.utf8ToUtf16Le(&w, s) catch return;
    p.text(w[0..n], self.gfx.text, .{ .left = inner.left, .top = y.*, .right = inner.right, .bottom = y.* + line_h }, c);
    y.* += line_h;
}

/// 一行“标签  值”；窗格太窄放不下两栏时值换到下一行。
fn row(self: *App, p: App.Painter, inner: d2d.RectF, y: *f32, label: []const u16, value: []const u16) void {
    const pal = self.pal;
    const two = inner.right - inner.left >= label_w + 120;
    if (label.len > 0) p.text(label, self.gfx.text, .{ .left = inner.left, .top = y.*, .right = if (two) inner.left + label_w - 8 else inner.right, .bottom = y.* + line_h }, pal.text2);
    if (!two and label.len > 0) y.* += line_h;
    const vx = if (two) inner.left + label_w else inner.left;
    p.text(value, self.gfx.text, .{ .left = vx, .top = y.*, .right = inner.right, .bottom = y.* + line_h }, pal.text);
    y.* += line_h;
}

/// 可以改的一行：值的位置返回给调用方记下（没有值时显示灰色的“添加…”，提示能点）。
fn editRow(self: *App, p: App.Painter, inner: d2d.RectF, y: *f32, label: []const u16, value: []const u16, placeholder: bool) ?d2d.RectF {
    const pal = self.pal;
    const two = inner.right - inner.left >= label_w + 120;
    p.text(label, self.gfx.text, .{ .left = inner.left, .top = y.*, .right = if (two) inner.left + label_w - 8 else inner.right, .bottom = y.* + line_h }, pal.text2);
    if (!two) y.* += line_h;
    const vx = if (two) inner.left + label_w else inner.left;
    const r: d2d.RectF = .{ .left = vx - 4, .top = y.*, .right = inner.right, .bottom = y.* + line_h };
    p.text(value, self.gfx.text, .{ .left = vx, .top = y.*, .right = inner.right - 4, .bottom = y.* + line_h }, if (placeholder) pal.text2 else pal.text);
    y.* += line_h;
    return r;
}

/// “分级”一行：五颗星，点第 n 颗设成 n 星。
fn stars(self: *App, p: App.Painter, inner: d2d.RectF, y: *f32, n: u32) void {
    const pal = self.pal;
    const two = inner.right - inner.left >= label_w + 120;
    p.text(i18n.T("分级"), self.gfx.text, .{ .left = inner.left, .top = y.*, .right = if (two) inner.left + label_w - 8 else inner.right, .bottom = y.* + line_h }, pal.text2);
    if (!two) y.* += line_h;
    var x = if (two) inner.left + label_w else inner.left;
    const w: f32 = 20;
    for (0..5) |i| {
        const r: d2d.RectF = .{ .left = x, .top = y.*, .right = x + w, .bottom = y.* + line_h };
        self.dp_hits.stars[i] = r;
        const on = i < n;
        p.text(if (on) L("★") else L("☆"), self.gfx.text, r, if (on) pal.accent else pal.text2);
        x += w;
    }
    self.dp_hits.has_stars = true;
    self.dp_hits.rating = n;
    y.* += line_h;
}

/// 鼠标在详细信息窗格上滚滚轮（一格三行，和预览窗格的文本一样）。
pub fn onWheel(self: *App, notches: f32) void {
    const pv = &self.preview;
    const cur = @min(pv.dp_scroll, pv.dp_max);
    const next = std.math.clamp(cur - notches * 3 * line_h, 0, pv.dp_max);
    if (next == cur) return;
    self.endRename(true); // 编辑框不跟着滚，先提交
    pv.dp_scroll = next;
    self.invalidate();
}

fn inRect(r: d2d.RectF, x: f32, y: f32) bool {
    return x >= r.left and x < r.right and y >= r.top and y < r.bottom;
}

/// 在详细信息窗格里按下鼠标：点到可以改的地方就开始改。返回 true 表示处理了。
pub fn onClick(self: *App, x: f32, y: f32) bool {
    const h = self.dp_hits;
    const idx = h.idx orelse return false;
    if (idx >= self.list.items.len) return false;
    if (h.has_stars) for (h.stars, 1..) |r, n| if (inRect(r, x, y)) {
        // 再点当前的星数 = 清掉分级（资源管理器也是这样）
        const want: u32 = if (n == h.rating) 0 else @intCast(n);
        propcols.write(self, idx, .{ .what = .rating, .rating = mediaprops.ratingOfStars(want) });
        return true;
    };
    const fields = [_]struct { r: ?d2d.RectF, what: @FieldType(mediaprops.Edit, "what"), k: columns.Kind }{
        .{ .r = h.title, .what = .title, .k = .title },
        .{ .r = h.authors, .what = .authors, .k = .authors },
        .{ .r = h.tags, .what = .tags, .k = .tags },
    };
    for (fields) |f| {
        const r = f.r orelse continue;
        if (!inRect(r, x, y)) continue;
        // 编辑框里放完整的值（格式化后的文字，多值用“; ”隔开，提交时按分号拆回去）
        const cur: []const u16 = if (propcols.detail(self, idx)) |pr| switch (f.what) {
            .title => pr.title orelse &.{},
            .authors => pr.authors orelse &.{},
            .tags => pr.tags orelse &.{},
            .rating => &.{},
        } else &.{};
        const edit = self.createEdit(cur, .{ .left = r.left, .top = r.top + 1, .right = r.right, .bottom = r.bottom - 1 }, 1000, true) orelse return true;
        self.edit_kind = .prop;
        self.prop_editing = .{ .idx = idx, .what = f.what };
        _ = win32.SendMessageW(edit, win32.EM_SETSEL, 0, -1);
        return true;
    }
    return false;
}

/// 编辑框结束（回车或点到外面）：值变了就写回去。
pub fn onEditEnd(self: *App, text: []const u16) void {
    const e = self.prop_editing orelse return;
    self.prop_editing = null;
    if (e.idx >= self.list.items.len) return;
    const old: []const u16 = if (propcols.detail(self, e.idx)) |pr| switch (e.what) {
        .title => pr.title orelse &.{},
        .authors => pr.authors orelse &.{},
        .tags => pr.tags orelse &.{},
        .rating => &.{},
    } else &.{};
    if (std.mem.eql(u16, std.mem.trim(u16, old, &.{' '}), std.mem.trim(u16, text, &.{' '}))) return;
    propcols.write(self, e.idx, .{ .what = e.what, .text = text });
}

fn dateOf(buf: *[40]u16, ft: i64) ?[]const u16 {
    if (ft == 0) return null;
    const dt = App.localDateTime(ft) orelse return null;
    return core.format.dateTime(buf, dt);
}

/// “1.21 MB（1,269,760 字节）”；不到 1 KB 只写字节数。
pub fn sizeWithBytes(buf: *[80]u16, bytes: u64) []const u16 {
    var h: [40]u16 = undefined;
    const human = core.format.sizeHuman(&h, bytes);
    if (bytes < 1024) return join(buf, human, &.{}, &.{});
    var tmp: [40]u8 = undefined;
    const g = core.format.writeGrouped(&tmp, bytes);
    var gw: [40]u16 = undefined;
    for (g, 0..) |c, i| gw[i] = c;
    var tail: [48]u16 = undefined;
    const t = join(&tail, i18n.T("（"), gw[0..g.len], i18n.T(" 字节）"));
    return join(buf, human, t, &.{});
}

fn join(buf: []u16, a: []const u16, b: []const u16, c: []const u16) []const u16 {
    var n: usize = 0;
    for ([_][]const u16{ a, b, c }) |s| {
        const k = @min(s.len, buf.len - n);
        @memcpy(buf[n..][0..k], s[0..k]);
        n += k;
    }
    return buf[0..n];
}

test "多选汇总" {
    var s: Summary = .{};
    s.add(false, false, 100, 50);
    s.add(true, false, 0, 70);
    s.add(true, true, 1000, 0);
    try std.testing.expectEqual(@as(usize, 3), s.count);
    try std.testing.expectEqual(@as(u64, 1100), s.bytes);
    try std.testing.expect(s.partial);
    try std.testing.expectEqual(@as(i64, 50), s.oldest);
    try std.testing.expectEqual(@as(i64, 70), s.newest);
}

test "大小带字节数" {
    var b: [80]u16 = undefined;
    try std.testing.expectEqualSlices(u16, L("512 B"), sizeWithBytes(&b, 512));
    try std.testing.expectEqualSlices(u16, L("1.21 MB（1,269,760 字节）"), sizeWithBytes(&b, 1269760));
}
