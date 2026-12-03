//! 一个目录的全部条目，按“列”存储（std.MultiArrayList，SoA）。
//!
//! * 文件名不转码：直接保存内核返回的 UTF-16，全部拼在一个连续的 `names` 池里，
//!   每个条目只记 (偏移, 长度)。DirectWrite 直接吃 UTF-16，所以从内核到屏幕零转码。
//! * 排序只重排一个 u32 下标数组 `order`，不移动条目本身；
//!   比较函数按 (排序列, 方向) 在 comptime 特化，热循环里没有运行时分支去判断“按哪列排”。
//! * 按列存储让“按大小排序”只扫 `size` 一列，缓存友好。

const std = @import("std");
const Allocator = std.mem.Allocator;
const natural = @import("natural.zig");

pub const Attributes = std.os.windows.FILE.ATTRIBUTE;

pub const Entry = struct {
    name_off: u32,
    name_len: u16,
    /// 名字里文件夹部分的长度（含末尾的 `\`）。普通列表里为 0；
    /// 搜索结果的名字是相对搜索根的路径（`sub\dir\a.txt`），排序和显示只看最后一段。
    dir_len: u16,
    attrs: Attributes,
    /// 逻辑大小（EndOfFile），字节。
    size: u64,
    /// 最后写入时间，FILETIME 刻度（1601-01-01 起的 100ns）。
    mtime: i64,
    /// 创建时间、最后访问时间（同样的刻度；拿不到的来源为 0）。
    ctime: i64 = 0,
    atime: i64 = 0,
    /// 若是重解析点（符号链接、目录联接、OneDrive 占位符……）则为其 tag，否则为 0。
    reparse_tag: u32,
};

/// 排序 / 列。前四个是资源管理器详细信息视图的默认列，后面是可以在列标题右键菜单里加上的列。
/// dimensions 以后是 Shell 属性列：值不在列表里，排序时由调用方通过 `Ext` 传进来。
pub const SortKey = enum { name, size, modified, type, created, accessed, attributes, status, dimensions, duration, authors, title, tags, rating };

/// 按 Shell 属性列排序（值要另外读）。
pub fn isExt(key: SortKey) bool {
    return @backingInt(key) >= @backingInt(SortKey.dimensions);
}

/// 属性列排序用的值，按条目下标对应。数字列用 `num`（`ext_missing` 表示没有值），文字列用 `text`（空表示没有）。
/// 切片比列表短（或为空）时缺的都算没有值。没有值的不管升序降序都排在最后。
pub const Ext = struct {
    num: []const u64 = &.{},
    text: []const []const u16 = &.{},
};
pub const ext_missing = std.math.maxInt(u64);

/// 和资源管理器“显示隐藏的项目 / 隐藏受保护的操作系统文件”一样的过滤规则（进程内全局，UI 线程写，
/// 扫描线程在排序时读一次）。`show_hidden` 关时不显示带 HIDDEN 属性的项；`show_protected` 关时不显示
/// 同时带 HIDDEN 和 SYSTEM 的项（资源管理器把这类叫“受保护的操作系统文件”）。默认全显示，测试不受影响。
pub const Visibility = packed struct(u8) {
    hide_hidden: bool = false,
    hide_protected: bool = false,
    _: u6 = 0,

    pub inline fn shows(v: Visibility, a: Attributes) bool {
        if (!a.HIDDEN) return true;
        if (v.hide_hidden) return false;
        return !(v.hide_protected and a.SYSTEM);
    }
};

var visibility: std.atomic.Value(u8) = .init(0);

pub fn setVisibility(v: Visibility) void {
    visibility.store(@bitCast(v), .release);
}

pub fn getVisibility() Visibility {
    return @bitCast(visibility.load(.acquire));
}
pub const Direction = enum { asc, desc };

pub const List = struct {
    items: std.MultiArrayList(Entry) = .empty,
    names: std.ArrayList(u16) = .empty,
    /// 显示顺序：order[row] = 条目下标。
    order: std.ArrayList(u32) = .empty,
    dir_count: u32 = 0,
    file_count: u32 = 0,
    total_file_bytes: u64 = 0,
    /// 只算 `order` 里（没被隐藏过滤掉）的条目；状态栏显示这些。
    shown_dirs: u32 = 0,
    shown_files: u32 = 0,
    shown_bytes: u64 = 0,
    /// 不按隐藏规则过滤（回收站：删掉的隐藏文件也得能找到、还原；此电脑：盘符）。
    show_all: bool = false,

    pub fn deinit(self: *List, gpa: Allocator) void {
        self.items.deinit(gpa);
        self.names.deinit(gpa);
        self.order.deinit(gpa);
        self.* = undefined;
    }

    pub fn len(self: *const List) usize {
        return self.items.len;
    }

    /// 显示的行数（隐藏过滤之后）。
    pub fn rows(self: *const List) usize {
        return self.order.items.len;
    }

    /// 把下标 [from, items.len) 的新条目按当前过滤规则追加到 `order` 末尾（不排序；搜索流式结果用）。
    pub fn appendRows(self: *List, gpa: Allocator, from: usize) Allocator.Error!void {
        const vis: Visibility = if (self.show_all) .{} else getVisibility();
        const attrs = self.items.items(.attrs);
        const size = self.items.items(.size);
        try self.order.ensureUnusedCapacity(gpa, self.items.len - from);
        for (from..self.items.len) |i| {
            if (!vis.shows(attrs[i])) continue;
            self.order.appendAssumeCapacity(@intCast(i));
            self.count(attrs[i], size[i]);
        }
    }

    /// 第 `i` 项要从 `order` 里拿掉（搜索结果里被删掉的那几行）：从显示的计数里减掉它。
    pub fn uncount(self: *List, i: u32) void {
        const a = self.items.items(.attrs)[i];
        if (a.DIRECTORY) {
            self.shown_dirs -|= 1;
        } else {
            self.shown_files -|= 1;
            self.shown_bytes -%= self.items.items(.size)[i];
        }
    }

    inline fn count(self: *List, a: Attributes, size: u64) void {
        if (a.DIRECTORY) {
            self.shown_dirs += 1;
        } else {
            self.shown_files += 1;
            self.shown_bytes +%= size;
        }
    }

    pub const NewEntry = struct {
        attrs: Attributes,
        size: u64,
        mtime: i64,
        ctime: i64 = 0,
        atime: i64 = 0,
        reparse_tag: u32 = 0,
    };

    /// `name` 的对齐可以是 1：直接从内核缓冲区复制，不需要调用方先对齐。
    pub fn append(self: *List, gpa: Allocator, file_name: []align(1) const u16, e: NewEntry) Allocator.Error!void {
        if (file_name.len > std.math.maxInt(u16) or self.names.items.len + file_name.len > std.math.maxInt(u32))
            return error.OutOfMemory;
        const off: u32 = @intCast(self.names.items.len);
        const dst = try self.names.addManyAsSlice(gpa, file_name.len);
        for (dst, file_name) |*d, s| d.* = s;
        errdefer self.names.shrinkRetainingCapacity(off);

        var dir_len: u16 = 0;
        var i = file_name.len;
        while (i > 0) : (i -= 1) if (file_name[i - 1] == '\\') {
            dir_len = @intCast(i);
            break;
        };
        try self.items.append(gpa, .{
            .name_off = off,
            .name_len = @intCast(file_name.len),
            .dir_len = dir_len,
            .attrs = e.attrs,
            .size = e.size,
            .mtime = e.mtime,
            .ctime = e.ctime,
            .atime = e.atime,
            .reparse_tag = e.reparse_tag,
        });
        if (e.attrs.DIRECTORY) {
            self.dir_count += 1;
        } else {
            self.file_count += 1;
            self.total_file_bytes +%= e.size;
        }
    }

    pub fn name(self: *const List, index: u32) []const u16 {
        const s = self.items.slice();
        const off = s.items(.name_off)[index];
        return self.names.items[off..][0..s.items(.name_len)[index]];
    }

    /// 最后一段（搜索结果里的文件名；普通列表里就是 name）。
    pub fn baseName(self: *const List, index: u32) []const u16 {
        return self.name(index)[self.items.items(.dir_len)[index]..];
    }

    /// 文件夹部分（不含末尾的 `\`）；普通列表里为空。
    pub fn folder(self: *const List, index: u32) []const u16 {
        const d = self.items.items(.dir_len)[index];
        return if (d == 0) &.{} else self.name(index)[0 .. d - 1];
    }

    /// 重建 `order` 并排序。文件夹和文件分两段（和资源管理器一致）：升序时文件夹在前，降序时在后。
    /// 被隐藏过滤掉的条目不进 `order`（也就不会被显示、选中或操作）。
    pub fn sort(self: *List, gpa: Allocator, key: SortKey, dir: Direction) Allocator.Error!void {
        return self.sortWith(gpa, key, dir, .{});
    }

    /// 同 `sort`，属性列的值从 `ext` 取。
    pub fn sortWith(self: *List, gpa: Allocator, key: SortKey, dir: Direction, ext: Ext) Allocator.Error!void {
        const s = self.items.slice();
        const vis: Visibility = if (self.show_all) .{} else getVisibility();
        try self.order.ensureTotalCapacity(gpa, self.items.len);
        self.order.clearRetainingCapacity();
        self.shown_dirs = 0;
        self.shown_files = 0;
        self.shown_bytes = 0;
        if (@as(u8, @bitCast(vis)) == 0) {
            self.order.items.len = self.items.len;
            for (self.order.items, 0..) |*o, i| o.* = @intCast(i);
            self.shown_dirs = self.dir_count;
            self.shown_files = self.file_count;
            self.shown_bytes = self.total_file_bytes;
        } else {
            for (s.items(.attrs), s.items(.size), 0..) |a, size, i| {
                if (!vis.shows(a)) continue;
                self.order.appendAssumeCapacity(@intCast(i));
                self.count(a, size);
            }
        }

        const cols: Columns = .{
            .names = self.names.items,
            .name_off = s.items(.name_off),
            .name_len = s.items(.name_len),
            .dir_len = s.items(.dir_len),
            .attrs = s.items(.attrs),
            .size = s.items(.size),
            .mtime = s.items(.mtime),
            .ctime = s.items(.ctime),
            .atime = s.items(.atime),
            .ext = ext,
        };
        // 运行时的 (key, dir) 只在这里分派一次，之后进入 8 个 comptime 特化版本之一。
        switch (key) {
            inline else => |k| switch (dir) {
                inline else => |d| std.sort.pdq(u32, self.order.items, cols, Comparator(k, d).lessThan),
            },
        }
    }
};

const Columns = struct {
    names: []const u16,
    name_off: []const u32,
    name_len: []const u16,
    dir_len: []const u16,
    attrs: []const Attributes,
    size: []const u64,
    mtime: []const i64,
    ctime: []const i64,
    atime: []const i64,
    ext: Ext,

    inline fn num(c: Columns, i: u32) u64 {
        return if (i < c.ext.num.len) c.ext.num[i] else ext_missing;
    }
    inline fn text(c: Columns, i: u32) []const u16 {
        return if (i < c.ext.text.len) c.ext.text[i] else &.{};
    }

    /// 排序用最后一段；同名时再比完整路径（见 Comparator）
    inline fn nameOf(c: Columns, i: u32) []const u16 {
        return c.names[c.name_off[i] + c.dir_len[i] ..][0 .. c.name_len[i] - c.dir_len[i]];
    }
    inline fn fullName(c: Columns, i: u32) []const u16 {
        return c.names[c.name_off[i]..][0..c.name_len[i]];
    }
};

/// 扩展名（不含点）。没有扩展名或以点开头的隐藏文件名（如 `.gitignore`）返回空。
pub fn extension(name: []const u16) []const u16 {
    const dot = std.mem.lastIndexOfScalar(u16, name, '.') orelse return &.{};
    if (dot == 0) return &.{};
    return name[dot + 1 ..];
}

/// “属性”列显示的字母（和资源管理器一样的顺序：R H S A … ），按这串字母排序。
pub fn attrLetters(a: Attributes, buf: *[8]u16) []const u16 {
    var n: usize = 0;
    const flags = [_]struct { on: bool, ch: u16 }{
        .{ .on = a.READONLY, .ch = 'R' },
        .{ .on = a.HIDDEN, .ch = 'H' },
        .{ .on = a.SYSTEM, .ch = 'S' },
        .{ .on = a.ARCHIVE, .ch = 'A' },
        .{ .on = a.COMPRESSED, .ch = 'C' },
        .{ .on = a.ENCRYPTED, .ch = 'E' },
        .{ .on = a.OFFLINE, .ch = 'O' },
        .{ .on = a.NOT_CONTENT_INDEXED, .ch = 'I' },
    };
    for (flags) |f| if (f.on) {
        buf[n] = f.ch;
        n += 1;
    };
    return buf[0..n];
}

/// 云盘（OneDrive 等）里一项的同步状态，只看属性（OneDrive 文档：
/// https://learn.microsoft.com/en-us/sharepoint/files-on-demand-windows ）：
/// PINNED = 始终保留在此设备上，UNPINNED = 仅联机可用，都没有 = 在此设备上可用。
/// RECALL_ON_DATA_ACCESS（内容不全在本地）和 OFFLINE 也算仅联机可用。
pub const CloudState = enum(u8) { online, local, pinned };

pub fn cloudState(a: Attributes) CloudState {
    if (a.PINNED) return .pinned;
    if (a.UNPINNED or a.RECALL_ON_DATA_ACCESS or a.OFFLINE) return .online;
    return .local;
}

test "云盘同步状态" {
    try std.testing.expectEqual(CloudState.pinned, cloudState(.{ .PINNED = true, .ARCHIVE = true }));
    try std.testing.expectEqual(CloudState.online, cloudState(.{ .UNPINNED = true }));
    try std.testing.expectEqual(CloudState.online, cloudState(.{ .RECALL_ON_DATA_ACCESS = true }));
    try std.testing.expectEqual(CloudState.local, cloudState(.{ .ARCHIVE = true }));
}

fn attrKey(a: Attributes) u64 {
    var buf: [8]u16 = undefined;
    const l = attrLetters(a, &buf);
    var k: u64 = 0;
    for (0..8) |i| k = (k << 8) | (if (i < l.len) l[i] else 0);
    return k;
}

fn Comparator(comptime key: SortKey, comptime dir: Direction) type {
    return struct {
        fn lessThan(c: Columns, a: u32, b: u32) bool {
            // 文件夹和文件分成两段，不混排（资源管理器也是）；升序时文件夹在前，降序整个反过来，
            // 文件夹就到了最后——比如按修改日期降序，最新的文件在最上面，文件夹都在底下。
            // https://www.winhelponline.com/blog/sort-by-date-modified-folders-on-top/
            const da = c.attrs[a].DIRECTORY;
            const db = c.attrs[b].DIRECTORY;
            if (da != db) return if (dir == .asc) da else db;

            // 属性列：没有值的总在最后（不随方向反过来）
            switch (key) {
                .dimensions, .duration, .rating => {
                    const ma = c.num(a) == ext_missing;
                    if (ma != (c.num(b) == ext_missing)) return !ma;
                },
                .authors, .title, .tags => {
                    const ma = c.text(a).len == 0;
                    if (ma != (c.text(b).len == 0)) return !ma;
                },
                else => {},
            }

            var o: std.math.Order = switch (key) {
                .name => natural.compare(c.nameOf(a), c.nameOf(b)),
                // 文件夹的 size 是算好的文件夹大小（没算的是 0，于是按名字排）
                .size => std.math.order(c.size[a], c.size[b]),
                .modified => std.math.order(c.mtime[a], c.mtime[b]),
                .type => if (da) .eq else natural.compare(extension(c.nameOf(a)), extension(c.nameOf(b))),
                .created => std.math.order(c.ctime[a], c.ctime[b]),
                .accessed => std.math.order(c.atime[a], c.atime[b]),
                .attributes => std.math.order(attrKey(c.attrs[a]), attrKey(c.attrs[b])),
                .status => std.math.order(@backingInt(cloudState(c.attrs[a])), @backingInt(cloudState(c.attrs[b]))),
                .dimensions, .duration, .rating => std.math.order(c.num(a), c.num(b)),
                .authors, .title, .tags => natural.compare(c.text(a), c.text(b)),
            };
            if (key != .name and o == .eq) o = natural.compare(c.nameOf(a), c.nameOf(b));
            if (o == .eq) o = natural.compare(c.fullName(a), c.fullName(b));
            if (o == .eq) o = std.math.order(a, b); // 全序 → 结果确定
            return switch (dir) {
                .asc => o == .lt,
                .desc => o == .gt,
            };
        }
    };
}

// ---------------------------------------------------------------- tests

const L = std.unicode.utf8ToUtf16LeStringLiteral;
const t = std.testing;

fn testList(gpa: Allocator) !List {
    var list: List = .{};
    errdefer list.deinit(gpa);
    try list.append(gpa, L("b10.txt"), .{ .attrs = .{ .ARCHIVE = true }, .size = 300, .mtime = 3 });
    try list.append(gpa, L("B2.log"), .{ .attrs = .{ .ARCHIVE = true }, .size = 100, .mtime = 9 });
    try list.append(gpa, L("src"), .{ .attrs = .{ .DIRECTORY = true }, .size = 0, .mtime = 1 });
    try list.append(gpa, L("a.txt"), .{ .attrs = .{}, .size = 200, .mtime = 5 });
    try list.append(gpa, L("Docs"), .{ .attrs = .{ .DIRECTORY = true }, .size = 0, .mtime = 7 });
    return list;
}

fn expectOrder(list: *const List, want: []const []const u16) !void {
    try t.expectEqual(want.len, list.order.items.len);
    for (want, list.order.items) |w, idx| try t.expectEqualSlices(u16, w, list.name(idx));
}

test "统计" {
    var list = try testList(t.allocator);
    defer list.deinit(t.allocator);
    try t.expectEqual(@as(u32, 2), list.dir_count);
    try t.expectEqual(@as(u32, 3), list.file_count);
    try t.expectEqual(@as(u64, 600), list.total_file_bytes);
}

test "按名称排序：升序文件夹在前、降序在后，自然顺序" {
    var list = try testList(t.allocator);
    defer list.deinit(t.allocator);
    try list.sort(t.allocator, .name, .asc);
    try expectOrder(&list, &.{ L("Docs"), L("src"), L("a.txt"), L("B2.log"), L("b10.txt") });
    try list.sort(t.allocator, .name, .desc);
    try expectOrder(&list, &.{ L("b10.txt"), L("B2.log"), L("a.txt"), L("src"), L("Docs") });
}

test "按大小、时间、类型排序" {
    var list = try testList(t.allocator);
    defer list.deinit(t.allocator);
    try list.sort(t.allocator, .size, .desc);
    try expectOrder(&list, &.{ L("b10.txt"), L("a.txt"), L("B2.log"), L("src"), L("Docs") });
    try list.sort(t.allocator, .modified, .asc);
    try expectOrder(&list, &.{ L("src"), L("Docs"), L("b10.txt"), L("a.txt"), L("B2.log") });
    // 降序：最新的文件在最上面，文件夹整段到最后（资源管理器按修改日期降序就是这样）
    try list.sort(t.allocator, .modified, .desc);
    try expectOrder(&list, &.{ L("B2.log"), L("a.txt"), L("b10.txt"), L("Docs"), L("src") });
    try list.sort(t.allocator, .type, .asc);
    try expectOrder(&list, &.{ L("Docs"), L("src"), L("B2.log"), L("a.txt"), L("b10.txt") });
}

test "按创建日期、访问日期、属性排序" {
    var list: List = .{};
    defer list.deinit(t.allocator);
    try list.append(t.allocator, L("x"), .{ .attrs = .{ .ARCHIVE = true }, .size = 1, .mtime = 0, .ctime = 30, .atime = 10 });
    try list.append(t.allocator, L("y"), .{ .attrs = .{ .READONLY = true, .ARCHIVE = true }, .size = 1, .mtime = 0, .ctime = 10, .atime = 30 });
    try list.append(t.allocator, L("z"), .{ .attrs = .{ .HIDDEN = true }, .size = 1, .mtime = 0, .ctime = 20, .atime = 20 });
    try list.sort(t.allocator, .created, .asc);
    try expectOrder(&list, &.{ L("y"), L("z"), L("x") });
    try list.sort(t.allocator, .accessed, .desc);
    try expectOrder(&list, &.{ L("y"), L("z"), L("x") });
    try list.sort(t.allocator, .attributes, .asc);
    try expectOrder(&list, &.{ L("x"), L("z"), L("y") }); // "A" < "H" < "RA"
    var buf: [8]u16 = undefined;
    try t.expectEqualSlices(u16, L("RA"), attrLetters(.{ .READONLY = true, .ARCHIVE = true }, &buf));
}

test "按属性列排序：值从 Ext 来，没有值的总在最后" {
    var list = try testList(t.allocator);
    defer list.deinit(t.allocator);
    // 下标：0 b10.txt, 1 B2.log, 2 src, 3 a.txt, 4 Docs
    const nums = [_]u64{ 500, ext_missing, ext_missing, 20 };
    try list.sortWith(t.allocator, .duration, .asc, .{ .num = &nums });
    try expectOrder(&list, &.{ L("Docs"), L("src"), L("a.txt"), L("b10.txt"), L("B2.log") });
    try list.sortWith(t.allocator, .duration, .desc, .{ .num = &nums });
    try expectOrder(&list, &.{ L("b10.txt"), L("a.txt"), L("B2.log"), L("src"), L("Docs") });
    const texts = [_][]const u16{ L("Zoe"), L("adam"), &.{}, &.{} };
    try list.sortWith(t.allocator, .authors, .asc, .{ .text = &texts });
    try expectOrder(&list, &.{ L("Docs"), L("src"), L("B2.log"), L("b10.txt"), L("a.txt") });
    // 扫描线程排的时候没有值：按名字
    try list.sort(t.allocator, .title, .asc);
    try expectOrder(&list, &.{ L("Docs"), L("src"), L("a.txt"), L("B2.log"), L("b10.txt") });
}

test "搜索结果：按最后一段排序，文件夹部分单独取" {
    var list: List = .{};
    defer list.deinit(t.allocator);
    try list.append(t.allocator, L("z\\a2.txt"), .{ .attrs = .{}, .size = 1, .mtime = 1 });
    try list.append(t.allocator, L("a\\b\\a10.txt"), .{ .attrs = .{}, .size = 1, .mtime = 1 });
    try list.append(t.allocator, L("a1.txt"), .{ .attrs = .{}, .size = 1, .mtime = 1 });
    try list.sort(t.allocator, .name, .asc);
    try expectOrder(&list, &.{ L("a1.txt"), L("z\\a2.txt"), L("a\\b\\a10.txt") });
    try t.expectEqualSlices(u16, L("a10.txt"), list.baseName(1));
    try t.expectEqualSlices(u16, L("a\\b"), list.folder(1));
    try t.expectEqualSlices(u16, L(""), list.folder(2));
}

test "隐藏过滤：隐藏项、受保护的系统文件" {
    var list = try testList(t.allocator);
    defer list.deinit(t.allocator);
    try list.append(t.allocator, L("h.txt"), .{ .attrs = .{ .HIDDEN = true }, .size = 7, .mtime = 1 });
    try list.append(t.allocator, L("pagefile.sys"), .{ .attrs = .{ .HIDDEN = true, .SYSTEM = true }, .size = 9, .mtime = 1 });
    defer setVisibility(.{});
    setVisibility(.{ .hide_protected = true });
    try list.sort(t.allocator, .name, .asc);
    try expectOrder(&list, &.{ L("Docs"), L("src"), L("a.txt"), L("B2.log"), L("b10.txt"), L("h.txt") });
    try t.expectEqual(@as(u32, 4), list.shown_files);
    try t.expectEqual(@as(u64, 607), list.shown_bytes);
    setVisibility(.{ .hide_hidden = true, .hide_protected = true });
    try list.sort(t.allocator, .name, .asc);
    try t.expectEqual(@as(usize, 5), list.rows());
    try t.expectEqual(@as(u32, 3), list.shown_files);
    // 流式追加也按规则过滤
    try list.append(t.allocator, L("h2"), .{ .attrs = .{ .HIDDEN = true }, .size = 1, .mtime = 1 });
    try list.append(t.allocator, L("v2"), .{ .attrs = .{}, .size = 1, .mtime = 1 });
    try list.appendRows(t.allocator, list.len() - 2);
    try t.expectEqual(@as(usize, 6), list.rows());
    setVisibility(.{});
    try list.sort(t.allocator, .name, .asc);
    try t.expectEqual(list.len(), list.rows());
}

test "extension" {
    try t.expectEqualSlices(u16, L("txt"), extension(L("a.b.txt")));
    try t.expectEqualSlices(u16, L(""), extension(L(".gitignore")));
    try t.expectEqualSlices(u16, L(""), extension(L("Makefile")));
}

test "append 不泄漏（OOM 注入）" {
    try t.checkAllAllocationFailures(t.allocator, struct {
        fn run(gpa: Allocator) !void {
            var list = try testList(gpa);
            defer list.deinit(gpa);
            try list.sort(gpa, .name, .asc);
        }
    }.run, .{});
}
