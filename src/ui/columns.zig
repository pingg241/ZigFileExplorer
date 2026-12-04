//! 详细信息视图的列：名称以外的列可以增减、拖动分隔线调宽（和资源管理器一样，右键列标题选列）。
//!
//! 名称列占剩下的宽度，其余列从右往左排（最后一列贴着内容区右边）。拖两列之间的分隔线时，
//! 左右两列互相让宽度；拖名称右边的分隔线时只改第一列，名称跟着变宽变窄。
//! 选了哪些列、各多宽存在 HKCU\Software\zfe 的 Columns（REG_BINARY），两栏共用。

const std = @import("std");
const core = @import("core");
const i18n = core.i18n;
const win32 = @import("../platform/win/win32.zig");
const App = @import("App.zig");

const L = std.unicode.utf8ToUtf16LeStringLiteral;

/// 后五个是 Shell 属性列（propcols.zig 在后台线程读）。
pub const Kind = enum(u8) { modified, type, size, created, accessed, attributes, status, dimensions, duration, authors, title, tags, rating };

pub const max = std.enums.values(Kind).len;
pub const min_w: f32 = 48;

pub const Col = struct { kind: Kind, width: f32 };

pub const Set = struct {
    cols: [max]Col = undefined,
    n: u8 = 0,

    pub const default: Set = blk: {
        var s: Set = .{};
        s.cols[0] = .{ .kind = .modified, .width = 160 };
        s.cols[1] = .{ .kind = .type, .width = 140 };
        s.cols[2] = .{ .kind = .size, .width = 110 };
        s.n = 3;
        break :blk s;
    };

    pub fn slice(s: *const Set) []const Col {
        return s.cols[0..s.n];
    }

    pub fn total(s: *const Set) f32 {
        var w: f32 = 0;
        for (s.slice()) |c| w += c.width;
        return w;
    }

    pub fn has(s: *const Set, k: Kind) bool {
        return s.indexOf(k) != null;
    }

    pub fn indexOf(s: *const Set, k: Kind) ?usize {
        for (s.slice(), 0..) |c, i| if (c.kind == k) return i;
        return null;
    }

    /// 打开 / 关掉一列。新列加在“大小”前面（大小靠右对齐，放最后好看），没有大小就加在最后；
    /// “状态”列紧挨着名称（资源管理器在 OneDrive 里就是这样排的）。
    pub fn toggle(s: *Set, k: Kind) void {
        if (s.indexOf(k)) |i| {
            std.mem.copyForwards(Col, s.cols[i .. s.n - 1], s.cols[i + 1 .. s.n]);
            s.n -= 1;
            return;
        }
        const at = if (k == .status) 0 else if (k != .size) (s.indexOf(.size) orelse s.n) else s.n;
        std.mem.copyBackwards(Col, s.cols[at + 1 .. s.n + 1], s.cols[at..s.n]);
        s.cols[at] = .{ .kind = k, .width = defaultWidth(k) };
        s.n += 1;
    }

    /// 第 `i` 列的左边（`name_right` 是名称列的右边）。
    pub fn left(s: *const Set, name_right: f32, i: usize) f32 {
        var x = name_right;
        for (s.cols[0..i]) |c| x += c.width;
        return x;
    }

    /// 拖动第 `b` 条分隔线（第 b 列的左边）`dx` DIP，从按下时的宽度 `w0` 算起。
    /// 名称列至少留 `name_room`。
    pub fn dragSplit(s: *Set, b: usize, w0: [max]f32, dx: f32, name_room: f32) void {
        if (b == 0) {
            // 名称 | 第一列：第一列变窄 = 名称变宽；名称变窄不能少于 name_room
            s.cols[0].width = std.math.clamp(w0[0] - dx, min_w, w0[0] + name_room);
            return;
        }
        // 两列之间：总宽不变，左边一列加多少右边一列就减多少
        const sum = w0[b - 1] + w0[b];
        const lw = std.math.clamp(w0[b - 1] + dx, min_w, sum - min_w);
        s.cols[b - 1].width = lw;
        s.cols[b].width = sum - lw;
    }

    pub fn widths(s: *const Set) [max]f32 {
        var w: [max]f32 = @splat(0);
        for (s.slice(), 0..) |c, i| w[i] = c.width;
        return w;
    }
};

pub fn defaultWidth(k: Kind) f32 {
    return switch (k) {
        .modified, .created, .accessed => 160,
        .type => 140,
        .size => 110,
        .attributes => 72,
        .status => 64,
        .dimensions => 110,
        .duration => 90,
        .authors, .title, .tags => 150,
        .rating => 100,
    };
}

pub fn label(k: Kind, recycle: bool) []const u16 {
    return switch (k) {
        .modified => if (recycle) i18n.T("删除日期") else i18n.T("修改日期"),
        .type => i18n.T("类型"),
        .size => i18n.T("大小"),
        .created => i18n.T("创建日期"),
        .accessed => i18n.T("访问日期"),
        .attributes => i18n.T("属性"),
        .status => i18n.T("状态"),
        .dimensions => i18n.T("尺寸"),
        .duration => i18n.T("时长"),
        .authors => i18n.T("作者"),
        .title => i18n.T("标题"),
        .tags => i18n.T("标记"),
        .rating => i18n.T("分级"),
    };
}

/// 属性列还不能排序（返回 null）。
pub fn sortKey(k: Kind) ?core.entries.SortKey {
    return switch (k) {
        .modified => .modified,
        .type => .type,
        .size => .size,
        .created => .created,
        .accessed => .accessed,
        .attributes => .attributes,
        .status => .status,
        .dimensions => .dimensions,
        .duration => .duration,
        .authors => .authors,
        .title => .title,
        .tags => .tags,
        .rating => .rating,
    };
}

pub fn rightAligned(k: Kind) bool {
    return k == .size;
}

// ---- 存取（两个字节一列：种类、宽度 / 2）

const zfe_key = L("Software\\zfe");

pub fn load() Set {
    var buf: [2 * max]u8 = undefined;
    var cb: u32 = buf.len;
    if (win32.RegGetValueW(win32.HKEY_CURRENT_USER, zfe_key, L("Columns"), win32.RRF_RT_REG_BINARY, null, &buf, &cb) != 0) return .default;
    if (cb == 0 or cb % 2 != 0) return .default;
    var s: Set = .{};
    var i: usize = 0;
    while (i < cb) : (i += 2) {
        const k = std.enums.fromInt(Kind, buf[i]) orelse return .default;
        if (s.has(k)) return .default;
        s.cols[s.n] = .{ .kind = k, .width = @max(min_w, @as(f32, @floatFromInt(buf[i + 1])) * 2) };
        s.n += 1;
    }
    return s;
}

/// `skip`：不存的那一列（进云盘时自动加上的“状态”列）。
pub fn save(s: *const Set, skip: ?Kind) void {
    var buf: [2 * max]u8 = undefined;
    var n: usize = 0;
    for (s.slice()) |c| {
        if (skip == c.kind) continue;
        buf[2 * n] = @backingInt(c.kind);
        buf[2 * n + 1] = @intFromFloat(std.math.clamp(@round(c.width / 2), 0, 255));
        n += 1;
    }
    _ = win32.RegSetKeyValueW(win32.HKEY_CURRENT_USER, zfe_key, L("Columns"), win32.REG_BINARY, &buf, @intCast(2 * n));
}

// ---- 列标题右键菜单

pub fn headerMenu(self: *App, pt: win32.POINT) void {
    const menu = win32.CreatePopupMenu() orelse return;
    defer _ = win32.DestroyMenu(menu);
    _ = win32.AppendMenuW(menu, win32.MF_STRING | win32.MF_CHECKED | win32.MF_GRAYED, 1, i18n.T("名称"));
    const all = [_]Kind{ .modified, .type, .size, .created, .accessed, .attributes, .status, .dimensions, .duration, .authors, .title, .tags, .rating };
    for (all) |k| {
        if (k == .dimensions) _ = win32.AppendMenuW(menu, win32.MF_SEPARATOR, 0, null);
        var z: [16:0]u16 = @splat(0);
        const t = label(k, false);
        @memcpy(z[0..t.len], t);
        _ = win32.AppendMenuW(menu, win32.MF_STRING | @as(u32, if (self.columns.has(k)) win32.MF_CHECKED else 0), 100 + @as(usize, @backingInt(k)), &z);
    }
    _ = win32.AppendMenuW(menu, win32.MF_SEPARATOR, 0, null);
    _ = win32.AppendMenuW(menu, win32.MF_STRING, 3, i18n.T("将所有列调整为合适的大小"));
    _ = win32.AppendMenuW(menu, win32.MF_STRING, 2, i18n.T("恢复默认的列"));
    const cmd = win32.TrackPopupMenuEx(menu, win32.TPM_RETURNCMD | win32.TPM_RIGHTBUTTON, pt.x, pt.y, self.hwnd, null);
    if (cmd == 2) {
        self.columns = .default;
    } else if (cmd == 3) {
        for (0..self.columns.n) |i| self.fitColumn(i);
    } else if (cmd >= 100 and cmd < 100 + max) {
        const k: Kind = @fromBackingInt(@intCast(cmd - 100));
        self.columns.toggle(k);
        // 按一列排序时把这一列关掉了：改回按名称排
        if (!self.columns.has(k) and sortKey(k) != null and self.sort_key == sortKey(k).?) {
            self.sort_key = .name;
            self.sort_dir = .asc;
            self.rememberView();
            self.resort();
        }
    } else return;
    // 手动开关过“状态”列，就不再当成自动加的
    if (cmd == 100 + @as(usize, @backingInt(Kind.status)) or cmd == 2) self.auto_status = false;
    self.saveColumns();
    self.invalidate();
}

test "增减列、分隔线拖动" {
    var s: Set = .default;
    try std.testing.expectEqual(@as(f32, 410), s.total());
    s.toggle(.created);
    try std.testing.expectEqual(Kind.created, s.cols[2].kind); // 加在“大小”前
    try std.testing.expectEqual(Kind.size, s.cols[3].kind);
    s.toggle(.type);
    try std.testing.expectEqual(@as(u8, 3), s.n);
    try std.testing.expectEqual(Kind.created, s.cols[1].kind);
    try std.testing.expectEqual(@as(f32, 890), s.left(1000 - s.total(), 2));
    const w0 = s.widths();
    s.dragSplit(1, w0, 30, 200);
    try std.testing.expectEqual(@as(f32, 190), s.cols[0].width);
    try std.testing.expectEqual(@as(f32, 130), s.cols[1].width);
    s.dragSplit(1, w0, 1000, 200);
    try std.testing.expectEqual(@as(f32, 320 - min_w), s.cols[0].width);
    s.dragSplit(0, w0, -500, 100);
    try std.testing.expectEqual(@as(f32, 260), s.cols[0].width); // 名称最多让出 100
    s.toggle(.status);
    try std.testing.expectEqual(Kind.status, s.cols[0].kind); // 状态紧挨名称
}
