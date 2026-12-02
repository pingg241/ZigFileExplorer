//! 详细信息窗格（Alt+Shift+P，和预览窗格占同一块地方，两个只开一个，和资源管理器一样）。
//!
//! 选中一项：上面是缩略图（没有就是大图标，由预览窗格的后台线程去取），下面是名称、类型和
//! 修改日期 / 大小 / 创建日期 / 访问日期 / 属性 / 位置；
//! 选中多项：“已选择 N 个项目”、总大小、修改日期的范围；
//! 什么都没选：当前文件夹的名字和项目数。
//! 文字都取列表里已有的信息，不读盘；只有缩略图在后台取。

const std = @import("std");
const core = @import("core");
const d2d = @import("../platform/win/d2d.zig");
const App = @import("App.zig");
const history = @import("history.zig");
const propcols = @import("propcols.zig");
const columns = @import("columns.zig");

const L = std.unicode.utf8ToUtf16LeStringLiteral;
const pad: f32 = 16;
const line_h: f32 = 22;
const label_w: f32 = 84;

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
    if (self.path.items.len == 0) return null; // 此电脑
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

    if (target(self)) |idx| {
        draw_image(self, p, image_box);
        var y = image_box.bottom + 12;
        const a = attrs[idx];
        title(self, p, inner, &y, self.displayName(self.list.baseName(idx), a), self.nameColor(a));
        p.text(self.type_names.get(self.list.baseName(idx), a.DIRECTORY), self.gfx.text, .{ .left = inner.left, .top = y, .right = inner.right, .bottom = y + line_h }, pal.text2);
        y += line_h + 8;
        p.hline(inner.left, inner.right, y - 4, pal.line);
        if (dateOf(&tb, mtimes[idx])) |t| row(self, p, inner, &y, L("修改日期"), t);
        if (!a.DIRECTORY or self.dirSizeKnown(idx)) {
            var big: [80]u16 = undefined;
            row(self, p, inner, &y, L("大小"), sizeWithBytes(&big, sizes[idx]));
        }
        if (dateOf(&tb, self.list.items.items(.ctime)[idx])) |t| row(self, p, inner, &y, L("创建日期"), t);
        if (dateOf(&tb, self.list.items.items(.atime)[idx])) |t| row(self, p, inner, &y, L("访问日期"), t);
        var ab: [8]u16 = undefined;
        const letters = core.entries.attrLetters(a, &ab);
        if (letters.len > 0) row(self, p, inner, &y, L("属性"), letters);
        // Shell 属性（尺寸、时长、作者、标题、标记）：后台读，读到了才有这几行
        if (propcols.detail(self, idx)) |pr| {
            const kinds = [_]struct { k: columns.Kind, l: []const u16 }{
                .{ .k = .dimensions, .l = L("尺寸") },
                .{ .k = .duration, .l = L("时长") },
                .{ .k = .title, .l = L("标题") },
                .{ .k = .authors, .l = L("作者") },
                .{ .k = .tags, .l = L("标记") },
            };
            for (kinds) |kd| {
                const v = propcols.format(pr, kd.k, &tb);
                if (v.len > 0) row(self, p, inner, &y, kd.l, v);
            }
        }
        const folder = self.list.folder(idx);
        if (folder.len > 0) row(self, p, inner, &y, L("位置"), folder);
        return;
    }

    var y = inner.top;
    const n_sel = self.selected.count();
    if (n_sel == 0) {
        // 没选：当前位置和项目数
        title(self, p, inner, &y, history.label(self.path.items), pal.text);
        var cb: [64]u8 = undefined;
        const s = std.fmt.bufPrint(&cb, "{d} 个项目", .{self.list.rows()}) catch "";
        text8(self, p, inner, &y, s, pal.text2);
        return;
    }
    var sum: Summary = .{};
    var it = self.selected.iterator(.{});
    while (it.next()) |i| sum.add(attrs[i].DIRECTORY, self.dirSizeKnown(@intCast(i)), sizes[i], mtimes[i]);
    var cb: [64]u8 = undefined;
    const s = std.fmt.bufPrint(&cb, "已选择 {d} 个项目", .{sum.count}) catch "";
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
        row(self, p, inner, &y, L("修改日期"), t);
    }
    if (sum.bytes > 0 or !sum.partial) {
        var big: [80]u16 = undefined;
        const t = sizeWithBytes(&big, sum.bytes);
        row(self, p, inner, &y, L("大小"), t);
        if (sum.partial) row(self, p, inner, &y, &.{}, L("（不含还没算出大小的文件夹）"));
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
    if (y.* + line_h > inner.bottom) return;
    const pal = self.pal;
    const two = inner.right - inner.left >= label_w + 120;
    if (label.len > 0) p.text(label, self.gfx.text, .{ .left = inner.left, .top = y.*, .right = if (two) inner.left + label_w - 8 else inner.right, .bottom = y.* + line_h }, pal.text2);
    if (!two and label.len > 0) y.* += line_h;
    const vx = if (two) inner.left + label_w else inner.left;
    p.text(value, self.gfx.text, .{ .left = vx, .top = y.*, .right = inner.right, .bottom = y.* + line_h }, pal.text);
    y.* += line_h;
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
    const t = join(&tail, L("（"), gw[0..g.len], L(" 字节）"));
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
