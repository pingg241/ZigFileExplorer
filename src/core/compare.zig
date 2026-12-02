//! 比较两个文件夹（双栏的“比较两栏”）：标出两边不一样的项，方便再用“复制到另一栏”同步。
//!
//! 按名字配对（不分大小写，和 NTFS 默认一样；这里只折叠 ASCII 字母，其余字符按原样比）：
//!   * 只有一边有的：标出那一边；
//!   * 两边都是文件：修改时间较新的一边标出；时间差在 2 秒以内（FAT/exFAT 的时间精度）算相同，
//!     这时大小不同就两边都标出；
//!   * 两边都是文件夹：不深入比较里面的内容（只看有没有）；一边文件一边文件夹：两边都标出。
//! 只看显示出来的项（`order`），被隐藏规则过滤掉的不参与。

const std = @import("std");
const Allocator = std.mem.Allocator;
const entries = @import("entries.zig");

pub const Result = struct {
    only_a: u32 = 0,
    only_b: u32 = 0,
    newer_a: u32 = 0,
    newer_b: u32 = 0,
    size_differs: u32 = 0,
    same: u32 = 0,
};

/// FILETIME 刻度（100 ns）下的 2 秒
const tolerance: i64 = 2 * 10_000_000;

const Ctx = struct {
    pub fn hash(_: Ctx, k: []const u16) u64 {
        var h = std.hash.Wyhash.init(0);
        for (k) |c| {
            const f = fold(c);
            h.update(std.mem.asBytes(&f));
        }
        return h.final();
    }
    pub fn eql(_: Ctx, a: []const u16, b: []const u16) bool {
        if (a.len != b.len) return false;
        for (a, b) |x, y| if (fold(x) != fold(y)) return false;
        return true;
    }
};

inline fn fold(c: u16) u16 {
    return if (c >= 'a' and c <= 'z') c - 32 else c;
}

/// 结果写进 `mark_a` / `mark_b`（按条目下标，长度至少是各自列表的条目数；调用方先清空）。
pub fn diff(gpa: Allocator, a: *const entries.List, b: *const entries.List, mark_a: *std.DynamicBitSetUnmanaged, mark_b: *std.DynamicBitSetUnmanaged) Allocator.Error!Result {
    var map: std.HashMapUnmanaged([]const u16, u32, Ctx, 80) = .empty;
    defer map.deinit(gpa);
    try map.ensureTotalCapacity(gpa, @intCast(b.rows()));
    for (b.order.items) |i| map.putAssumeCapacity(b.baseName(i), i);

    var r: Result = .{};
    const aa = a.items.slice();
    const bb = b.items.slice();
    var seen_b = try std.DynamicBitSetUnmanaged.initEmpty(gpa, b.len());
    defer seen_b.deinit(gpa);
    for (a.order.items) |i| {
        const j = map.get(a.baseName(i)) orelse {
            mark_a.set(i);
            r.only_a += 1;
            continue;
        };
        seen_b.set(j);
        const da = aa.items(.attrs)[i].DIRECTORY;
        const db = bb.items(.attrs)[j].DIRECTORY;
        if (da != db) {
            mark_a.set(i);
            mark_b.set(j);
            r.size_differs += 1;
            continue;
        }
        if (da) {
            r.same += 1;
            continue;
        }
        const ta = aa.items(.mtime)[i];
        const tb = bb.items(.mtime)[j];
        if (ta - tb > tolerance) {
            mark_a.set(i);
            r.newer_a += 1;
        } else if (tb - ta > tolerance) {
            mark_b.set(j);
            r.newer_b += 1;
        } else if (aa.items(.size)[i] != bb.items(.size)[j]) {
            mark_a.set(i);
            mark_b.set(j);
            r.size_differs += 1;
        } else r.same += 1;
    }
    for (b.order.items) |j| {
        if (!seen_b.isSet(j)) {
            mark_b.set(j);
            r.only_b += 1;
        }
    }
    return r;
}

test "diff：只有一边有、较新、大小不同、相同" {
    const L = std.unicode.utf8ToUtf16LeStringLiteral;
    const gpa = std.testing.allocator;
    var a: entries.List = .{};
    defer a.deinit(gpa);
    var b: entries.List = .{};
    defer b.deinit(gpa);
    const s = 10_000_000;
    try a.append(gpa, L("only-a.txt"), .{ .attrs = .{}, .size = 1, .mtime = 100 * s });
    try a.append(gpa, L("New.txt"), .{ .attrs = .{}, .size = 1, .mtime = 200 * s });
    try a.append(gpa, L("same.txt"), .{ .attrs = .{}, .size = 5, .mtime = 100 * s });
    try a.append(gpa, L("size.txt"), .{ .attrs = .{}, .size = 5, .mtime = 100 * s });
    try a.append(gpa, L("dir"), .{ .attrs = .{ .DIRECTORY = true }, .size = 0, .mtime = 1 });
    try a.append(gpa, L("old.txt"), .{ .attrs = .{}, .size = 1, .mtime = 100 * s });
    try b.append(gpa, L("new.TXT"), .{ .attrs = .{}, .size = 1, .mtime = 100 * s });
    try b.append(gpa, L("same.txt"), .{ .attrs = .{}, .size = 5, .mtime = 101 * s }); // 1 秒以内算相同
    try b.append(gpa, L("size.txt"), .{ .attrs = .{}, .size = 6, .mtime = 100 * s });
    try b.append(gpa, L("DIR"), .{ .attrs = .{ .DIRECTORY = true }, .size = 0, .mtime = 9 });
    try b.append(gpa, L("old.txt"), .{ .attrs = .{}, .size = 1, .mtime = 300 * s });
    try b.append(gpa, L("only-b"), .{ .attrs = .{ .DIRECTORY = true }, .size = 0, .mtime = 1 });
    try a.sort(gpa, .name, .asc);
    try b.sort(gpa, .name, .asc);
    var ma = try std.DynamicBitSetUnmanaged.initEmpty(gpa, a.len());
    defer ma.deinit(gpa);
    var mb = try std.DynamicBitSetUnmanaged.initEmpty(gpa, b.len());
    defer mb.deinit(gpa);
    const r = try diff(gpa, &a, &b, &ma, &mb);
    try std.testing.expectEqual(Result{ .only_a = 1, .only_b = 1, .newer_a = 1, .newer_b = 1, .size_differs = 1, .same = 2 }, r);
    // a：only-a、New、size 被标出
    try std.testing.expect(ma.isSet(0) and ma.isSet(1) and !ma.isSet(2) and ma.isSet(3) and !ma.isSet(4) and !ma.isSet(5));
    // b：size、old、only-b 被标出
    try std.testing.expect(!mb.isSet(0) and !mb.isSet(1) and mb.isSet(2) and !mb.isSet(3) and mb.isSet(4) and mb.isSet(5));
}
