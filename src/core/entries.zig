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
    /// 若是重解析点（符号链接、目录联接、OneDrive 占位符……）则为其 tag，否则为 0。
    reparse_tag: u32,
};

pub const SortKey = enum { name, size, modified, type };
pub const Direction = enum { asc, desc };

pub const List = struct {
    items: std.MultiArrayList(Entry) = .empty,
    names: std.ArrayList(u16) = .empty,
    /// 显示顺序：order[row] = 条目下标。
    order: std.ArrayList(u32) = .empty,
    dir_count: u32 = 0,
    file_count: u32 = 0,
    total_file_bytes: u64 = 0,

    pub fn deinit(self: *List, gpa: Allocator) void {
        self.items.deinit(gpa);
        self.names.deinit(gpa);
        self.order.deinit(gpa);
        self.* = undefined;
    }

    pub fn len(self: *const List) usize {
        return self.items.len;
    }

    pub const NewEntry = struct {
        attrs: Attributes,
        size: u64,
        mtime: i64,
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

    /// 重建 `order` 并排序。文件夹总是排在文件前面（和资源管理器一致），方向只影响组内顺序。
    pub fn sort(self: *List, gpa: Allocator, key: SortKey, dir: Direction) Allocator.Error!void {
        const n: u32 = @intCast(self.items.len);
        try self.order.resize(gpa, n);
        for (self.order.items, 0..) |*o, i| o.* = @intCast(i);

        const s = self.items.slice();
        const cols: Columns = .{
            .names = self.names.items,
            .name_off = s.items(.name_off),
            .name_len = s.items(.name_len),
            .dir_len = s.items(.dir_len),
            .attrs = s.items(.attrs),
            .size = s.items(.size),
            .mtime = s.items(.mtime),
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

fn Comparator(comptime key: SortKey, comptime dir: Direction) type {
    return struct {
        fn lessThan(c: Columns, a: u32, b: u32) bool {
            const da = c.attrs[a].DIRECTORY;
            const db = c.attrs[b].DIRECTORY;
            if (da != db) return da;

            var o: std.math.Order = switch (key) {
                .name => natural.compare(c.nameOf(a), c.nameOf(b)),
                .size => if (da) .eq else std.math.order(c.size[a], c.size[b]),
                .modified => std.math.order(c.mtime[a], c.mtime[b]),
                .type => if (da) .eq else natural.compare(extension(c.nameOf(a)), extension(c.nameOf(b))),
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

test "按名称排序：文件夹在前，自然顺序" {
    var list = try testList(t.allocator);
    defer list.deinit(t.allocator);
    try list.sort(t.allocator, .name, .asc);
    try expectOrder(&list, &.{ L("Docs"), L("src"), L("a.txt"), L("B2.log"), L("b10.txt") });
    try list.sort(t.allocator, .name, .desc);
    try expectOrder(&list, &.{ L("src"), L("Docs"), L("b10.txt"), L("B2.log"), L("a.txt") });
}

test "按大小、时间、类型排序" {
    var list = try testList(t.allocator);
    defer list.deinit(t.allocator);
    try list.sort(t.allocator, .size, .desc);
    try expectOrder(&list, &.{ L("src"), L("Docs"), L("b10.txt"), L("a.txt"), L("B2.log") });
    try list.sort(t.allocator, .modified, .asc);
    try expectOrder(&list, &.{ L("src"), L("Docs"), L("b10.txt"), L("a.txt"), L("B2.log") });
    try list.sort(t.allocator, .type, .asc);
    try expectOrder(&list, &.{ L("Docs"), L("src"), L("B2.log"), L("a.txt"), L("b10.txt") });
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
