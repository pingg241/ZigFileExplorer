//! 同名冲突对话框的第二页“让我决定每个文件”（资源管理器的“选择要保留的文件”）：
//! 每个同名文件一行，左边是要放进去的那个，右边是目标里已有的那个，各带修改日期和大小，
//! 较新的日期、较大的大小用强调色标出来。每行勾哪边就留哪边：
//!   * 只勾左边：替换；只勾右边：跳过；两边都勾：保留两者（新的改名为“名字 (2).扩展名”）。
//! 每行至少勾一边才能“继续”。列头的复选框一次勾 / 取消整列；
//! “跳过日期和大小相同的文件”勾上后，那些行不再列出，直接跳过。
//! 只在同名的都是文件时提供（同名文件夹要合并，资源管理器会把里面的文件也展开问，这里不做）。

const std = @import("std");
const core = @import("core");
const i18n = core.i18n;
const win32 = @import("../platform/win/win32.zig");
const d2d = @import("../platform/win/d2d.zig");
const App = @import("App.zig");
const history = @import("history.zig");

const L = std.unicode.utf8ToUtf16LeStringLiteral;

pub const Info = struct {
    size: u64 = 0,
    /// FILETIME 刻度；0 = 没读到
    mtime: i64 = 0,
};

pub const Row = struct {
    /// job.names 里的下标
    idx: u32,
    src: Info,
    dst: Info,
    keep_src: bool = false,
    keep_dst: bool = false,

    fn same(r: Row) bool {
        return r.src.mtime != 0 and r.src.size == r.dst.size and r.src.mtime == r.dst.mtime;
    }
};

pub const Each = struct {
    rows: []Row,
    scroll: f32 = 0,
    /// 键盘焦点：行 + 列（0 = 左，1 = 右）
    row: u32 = 0,
    col: u1 = 0,
    skip_same: bool = false,
    n_same: u32 = 0,

    pub fn destroy(e: *Each, gpa: std.mem.Allocator) void {
        gpa.free(e.rows);
        gpa.destroy(e);
    }

    /// 列出来的第 k 行（勾了“跳过相同的”时那些行不算）。
    fn visible(e: *const Each, k: usize) ?*Row {
        var n: usize = 0;
        for (e.rows) |*r| {
            if (e.skip_same and r.same()) continue;
            if (n == k) return r;
            n += 1;
        }
        return null;
    }

    fn count(e: *const Each) u32 {
        return @intCast(e.rows.len - (if (e.skip_same) e.n_same else 0));
    }

    fn ready(e: *const Each) bool {
        for (e.rows) |r| {
            if (e.skip_same and r.same()) continue;
            if (!r.keep_src and !r.keep_dst) return false;
        }
        return true;
    }
};

fn info(path: []const u16) Info {
    var z: [core.path.max_len + 1]u16 = undefined;
    if (path.len > core.path.max_len) return .{};
    @memcpy(z[0..path.len], path);
    z[path.len] = 0;
    var d: win32.WIN32_FILE_ATTRIBUTE_DATA = undefined;
    if (!win32.GetFileAttributesExW(z[0..path.len :0], win32.GetFileExInfoStandard, &d).toBool()) return .{};
    return .{
        .size = (@as(u64, d.nFileSizeHigh) << 32) | d.nFileSizeLow,
        .mtime = @bitCast((@as(u64, d.ftLastWriteTime[1]) << 32) | d.ftLastWriteTime[0]),
    };
}

/// 为 `job` 里每个同名项读两边的日期和大小。
pub fn create(gpa: std.mem.Allocator, job: *const App.CopyJob) ?*Each {
    const rows = gpa.alloc(Row, job.n_conflicts) catch return null;
    var n: usize = 0;
    var a: [core.path.max_len + 1]u16 = undefined;
    var b: [core.path.max_len + 1]u16 = undefined;
    var same: u32 = 0;
    for (job.names, 0..) |name, i| {
        if (!job.flags[i].conflict or n == rows.len) continue;
        const sp = core.path.join(a[0..core.path.max_len], job.src_dir, name) catch continue;
        const dp = core.path.join(b[0..core.path.max_len], job.dst_dir, name) catch continue;
        rows[n] = .{ .idx = @intCast(i), .src = info(sp), .dst = info(dp) };
        if (rows[n].same()) same += 1;
        n += 1;
    }
    const e = gpa.create(Each) catch {
        gpa.free(rows);
        return null;
    };
    e.* = .{ .rows = rows[0..n], .n_same = same };
    if (n < rows.len) e.rows = gpa.realloc(rows, n) catch rows[0..n];
    return e;
}

// ---------------------------------------------------------------- 几何

const dlg_w: f32 = 640;
const row_h: f32 = 64;
const head_h: f32 = 30;

const Geo = struct {
    dlg: d2d.RectF,
    /// “跳过相同的”那一行（没有相同的时为 null）
    same: ?d2d.RectF,
    head: d2d.RectF,
    list: d2d.RectF,
    cont: d2d.RectF,
    cancel: d2d.RectF,

    fn half(g: Geo, col: u1) f32 {
        const mid = (g.list.left + g.list.right) / 2;
        return if (col == 0) g.list.left else mid + 8;
    }
};

fn geo(self: *const App, e: *const Each) Geo {
    const top_part: f32 = 80 + (if (e.n_same > 0) @as(f32, 32) else 0);
    const want = top_part + head_h + @as(f32, @floatFromInt(@max(1, e.count()))) * row_h + 72;
    const h = @min(want, @max(300, self.height - 80));
    const w = @min(dlg_w, self.width - 40);
    const cx = self.width / 2;
    const cy = self.height / 2;
    const d: d2d.RectF = .{ .left = cx - w / 2, .top = cy - h / 2, .right = cx + w / 2, .bottom = cy + h / 2 };
    const ht = d.top + top_part;
    return .{
        .dlg = d,
        .same = if (e.n_same > 0) .{ .left = d.left + 20, .top = d.top + 76, .right = d.right - 20, .bottom = d.top + 102 } else null,
        .head = .{ .left = d.left + 20, .top = ht, .right = d.right - 20, .bottom = ht + head_h },
        .list = .{ .left = d.left + 20, .top = ht + head_h, .right = d.right - 20, .bottom = d.bottom - 64 },
        .cont = .{ .left = d.right - 20 - 96 - 8 - 96, .top = d.bottom - 48, .right = d.right - 20 - 96 - 8, .bottom = d.bottom - 16 },
        .cancel = .{ .left = d.right - 20 - 96, .top = d.bottom - 48, .right = d.right - 20, .bottom = d.bottom - 16 },
    };
}

fn checkAt(x: f32, top: f32) d2d.RectF {
    return .{ .left = x, .top = top, .right = x + 16, .bottom = top + 16 };
}

fn inside(r: d2d.RectF, x: f32, y: f32) bool {
    return x >= r.left and x < r.right and y >= r.top and y < r.bottom;
}

fn maxScroll(g: Geo, e: *const Each) f32 {
    return @max(0, @as(f32, @floatFromInt(e.count())) * row_h - (g.list.bottom - g.list.top));
}

fn ensureVisible(self: *const App, e: *Each) void {
    const g = geo(self, e);
    const y = @as(f32, @floatFromInt(e.row)) * row_h;
    const view = g.list.bottom - g.list.top;
    if (y < e.scroll) e.scroll = y;
    if (y + row_h > e.scroll + view) e.scroll = y + row_h - view;
    e.scroll = std.math.clamp(e.scroll, 0, maxScroll(g, e));
}

// ---------------------------------------------------------------- 输入

pub const Outcome = enum { none, back, cont };

pub fn onMouseDown(self: *App, e: *Each, x: f32, y: f32) Outcome {
    const g = geo(self, e);
    if (inside(g.cancel, x, y)) return .back;
    if (inside(g.cont, x, y)) return if (e.ready()) .cont else .none;
    if (g.same) |s| if (inside(s, x, y)) {
        e.skip_same = !e.skip_same;
        e.row = 0;
        e.scroll = 0;
        return .none;
    };
    if (inside(g.head, x, y)) {
        // 列头：整列勾上（已经全勾了就全取消）
        const col: u1 = if (x >= g.half(1) - 8) 1 else 0;
        setColumn(e, col);
        return .none;
    }
    if (inside(g.list, x, y)) {
        const k: u32 = @intFromFloat(@floor((y - g.list.top + e.scroll) / row_h));
        const r = e.visible(k) orelse return .none;
        e.row = k;
        // 点在名字那一行以下的半边：勾 / 取消那一边
        const ry = g.list.top + @as(f32, @floatFromInt(k)) * row_h - e.scroll;
        if (y >= ry + 24) {
            e.col = if (x >= g.half(1) - 8) 1 else 0;
            toggle(r, e.col);
        }
    }
    return .none;
}

pub fn onWheel(self: *App, e: *Each, notches: f32) void {
    const g = geo(self, e);
    e.scroll = std.math.clamp(e.scroll - notches * row_h, 0, maxScroll(g, e));
}

pub fn onKey(self: *App, e: *Each, vk: usize) Outcome {
    const n = e.count();
    switch (vk) {
        win32.VK_ESCAPE => return .back,
        win32.VK_RETURN => return if (e.ready()) .cont else .none,
        win32.VK_UP => e.row -|= 1,
        win32.VK_DOWN => if (e.row + 1 < n) {
            e.row += 1;
        },
        win32.VK_LEFT => e.col = 0,
        win32.VK_RIGHT => e.col = 1,
        win32.VK_TAB => e.col +%= 1,
        win32.VK_SPACE => if (e.visible(e.row)) |r| toggle(r, e.col),
        else => {},
    }
    ensureVisible(self, e);
    return .none;
}

fn toggle(r: *Row, col: u1) void {
    if (col == 0) r.keep_src = !r.keep_src else r.keep_dst = !r.keep_dst;
}

fn columnAll(e: *const Each, col: u1) bool {
    var any = false;
    for (e.rows) |r| {
        if (e.skip_same and r.same()) continue;
        any = true;
        if (!(if (col == 0) r.keep_src else r.keep_dst)) return false;
    }
    return any;
}

fn setColumn(e: *Each, col: u1) void {
    const v = !columnAll(e, col);
    for (e.rows) |*r| {
        if (e.skip_same and r.same()) continue;
        if (col == 0) r.keep_src = v else r.keep_dst = v;
    }
}

/// 每行的结果：勾了“跳过相同的”时，相同的那些两边都不勾（= 跳过）。
pub fn finalize(e: *Each) void {
    if (!e.skip_same) return;
    for (e.rows) |*r| if (r.same()) {
        r.keep_src = false;
        r.keep_dst = true;
    };
}

// ---------------------------------------------------------------- 绘制

pub fn paint(self: *App, p: App.Painter, job: *const App.CopyJob, e: *Each) void {
    const pal = self.pal;
    const g = geo(self, e);
    const r = g.dlg;
    p.fillRound(r, 8, pal.toolbar);
    p.strokeRound(App.insetRect(r, 0.5), 8, pal.line, 1);

    var tb: [200]u16 = undefined;
    const title = fmt(&tb, "你要保留哪些文件？（{d} 个同名）", .{e.rows.len});
    p.text(title, self.gfx.address, .{ .left = r.left + 20, .top = r.top + 18, .right = r.right - 20, .bottom = r.top + 44 }, pal.text);
    p.text(i18n.T("两边都勾的，要放进去的那个改名为“名字 (2)”；只勾一边就留那一边"), self.gfx.text, .{ .left = r.left + 20, .top = r.top + 48, .right = r.right - 20, .bottom = r.top + 70 }, pal.text2);
    if (g.same) |s| {
        App.drawCheck(p, pal, checkAt(s.left, s.top + 4), e.skip_same);
        var sb: [120]u16 = undefined;
        p.text(fmt(&sb, "跳过日期和大小都相同的 {d} 个文件", .{e.n_same}), self.gfx.text, .{ .left = s.left + 24, .top = s.top, .right = s.right, .bottom = s.bottom }, pal.text);
    }

    // 列头
    var hb: [2][200]u16 = undefined;
    const heads = [2][]const u16{
        fmt(&hb[0], "来自“{f}”", .{W(history.label(job.src_dir))}),
        fmt(&hb[1], "“{f}”中已有的", .{W(history.label(job.dst_dir))}),
    };
    for (heads, 0..) |h, k| {
        const col: u1 = @intCast(k);
        const x = g.half(col);
        App.drawCheck(p, pal, checkAt(x, g.head.top + 6), columnAll(e, col));
        const right = if (col == 0) g.half(1) - 16 else g.head.right;
        p.text(h, self.gfx.text, .{ .left = x + 24, .top = g.head.top + 3, .right = right, .bottom = g.head.bottom - 3 }, pal.text2);
    }
    p.hline(g.head.left, g.head.right, g.head.bottom - 0.5, pal.line);

    // 行
    p.rt.pushClip(g.list);
    const view = g.list.bottom - g.list.top;
    const first: usize = @intFromFloat(@floor(e.scroll / row_h));
    const shown: usize = @intFromFloat(@ceil(view / row_h) + 1);
    var k = first;
    while (k < first + shown) : (k += 1) {
        const row = e.visible(k) orelse break;
        const y = g.list.top + @as(f32, @floatFromInt(k)) * row_h - e.scroll;
        if (k == e.row) p.fillRound(.{ .left = g.list.left - 6, .top = y + 2, .right = g.list.right + 6, .bottom = y + row_h - 2 }, 4, pal.hover);
        p.text(job.names[row.idx], self.gfx.text, .{ .left = g.list.left, .top = y + 4, .right = g.list.right, .bottom = y + 24 }, pal.text);
        const newer_src = row.src.mtime > row.dst.mtime;
        const newer_dst = row.dst.mtime > row.src.mtime;
        const bigger_src = row.src.size > row.dst.size;
        const bigger_dst = row.dst.size > row.src.size;
        inline for (.{ @as(u1, 0), @as(u1, 1) }) |col| {
            const x = g.half(col);
            const inf = if (col == 0) row.src else row.dst;
            const on = if (col == 0) row.keep_src else row.keep_dst;
            const cb = checkAt(x, y + 30);
            App.drawCheck(p, pal, cb, on);
            if (k == e.row and e.col == col) p.strokeRound(App.insetRect(cb, -3), 5, pal.accent, 1);
            var db: [40]u16 = undefined;
            const date: []const u16 = if (App.localDateTime(inf.mtime)) |dt| core.format.dateTime(&db, dt) else i18n.T("日期未知");
            const newer = if (col == 0) newer_src else newer_dst;
            const bigger = if (col == 0) bigger_src else bigger_dst;
            const right = if (col == 0) g.half(1) - 16 else g.list.right;
            const mid = x + 24 + (right - x - 24) * 0.6;
            p.text(date, self.gfx.text, .{ .left = x + 24, .top = y + 28, .right = mid, .bottom = y + 48 }, if (newer) pal.accent else pal.text2);
            var zb: [40]u16 = undefined;
            p.text(core.format.sizeHuman(&zb, inf.size), self.gfx.text_right, .{ .left = mid, .top = y + 28, .right = right, .bottom = y + 48 }, if (bigger) pal.accent else pal.text2);
        }
        p.hline(g.list.left, g.list.right, y + row_h - 0.5, pal.line);
    }
    p.rt.popClip();

    // 按钮
    const ready = e.ready();
    const hot_c = inside(g.cont, self.mouse_x, self.mouse_y);
    p.fillRound(g.cont, 4, if (!ready) pal.field else if (hot_c) pal.sel_hover else pal.accent);
    p.text(i18n.T("继续"), self.gfx.hint, g.cont, if (ready) pal.content else pal.text3);
    const hot_x = inside(g.cancel, self.mouse_x, self.mouse_y);
    p.fillRound(g.cancel, 4, if (hot_x) pal.hover else pal.field);
    p.strokeRound(App.insetRect(g.cancel, 0.5), 4, pal.field_border, 1);
    p.text(i18n.T("返回"), self.gfx.hint, g.cancel, pal.text);
}

// ---------------------------------------------------------------- 小工具

const W16 = struct {
    s: []const u16,
    pub fn format(self: W16, w: *std.Io.Writer) std.Io.Writer.Error!void {
        var it = std.unicode.Utf16LeIterator.init(self.s);
        while (it.nextCodepoint() catch null) |cp| {
            var b: [4]u8 = undefined;
            const n = std.unicode.utf8Encode(cp, &b) catch continue;
            try w.writeAll(b[0..n]);
        }
    }
};

fn W(s: []const u16) W16 {
    return .{ .s = s };
}

fn fmt(buf: []u16, comptime f: []const u8, args: anytype) []u16 {
    var tmp: [600]u8 = undefined;
    const s = i18n.bufPrint(&tmp, f, args) catch tmp[0..0];
    const n = std.unicode.utf8ToUtf16Le(buf, s) catch 0;
    return buf[0..n];
}

test "Each: 跳过相同的不列出，每行至少勾一边才能继续" {
    const gpa = std.testing.allocator;
    var rows = [_]Row{
        .{ .idx = 0, .src = .{ .size = 1, .mtime = 5 }, .dst = .{ .size = 1, .mtime = 5 } },
        .{ .idx = 1, .src = .{ .size = 2, .mtime = 6 }, .dst = .{ .size = 1, .mtime = 5 } },
    };
    _ = gpa;
    var e: Each = .{ .rows = &rows, .n_same = 1 };
    try std.testing.expect(!e.ready());
    try std.testing.expectEqual(@as(u32, 2), e.count());
    e.skip_same = true;
    try std.testing.expectEqual(@as(u32, 1), e.count());
    try std.testing.expectEqual(@as(u32, 1), e.visible(0).?.idx);
    setColumn(&e, 0);
    try std.testing.expect(e.ready());
    try std.testing.expect(!rows[0].keep_src); // 被跳过的那行不受整列勾选影响
    finalize(&e);
    try std.testing.expect(!rows[0].keep_src and rows[0].keep_dst);
}
