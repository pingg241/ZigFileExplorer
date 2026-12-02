//! 整卷文件名索引（NTFS 上从 MFT 读出来，见 platform/win/mft.zig）。
//!
//! 每个文件 / 文件夹一条：文件引用号（FRN）、父文件夹的 FRN、属性、名字。按列存（和 entries.zig 一样），
//! 名字都放在一个 UTF-16 大数组里。搜索就是顺着名字数组逐个匹配，按 CPU 核数切片并行；
//! 命中以后才沿着父 FRN 往上拼出路径。
//!
//! FRN 的低 48 位是 MFT 记录号，高 16 位是序号（记录重用时加一）。父引用里带着序号，
//! 这里用“记录号 → 下标”的稠密数组反查（记录号不会超过 MFT 的记录总数），比哈希表省内存也快。

const std = @import("std");
const search = @import("search.zig");

const Allocator = std.mem.Allocator;

pub const none: u32 = std.math.maxInt(u32);
/// NTFS 根目录固定是 5 号记录
pub const root_record: u64 = 5;
/// 0~15 号记录是元数据文件（$MFT、$LogFile……），11 号 $Extend 下面也都是
const first_user_record: u64 = 16;
const extend_record: u64 = 11;

fn eqlUnaligned(a: []const u16, b: []align(1) const u16) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| if (x != y) return false;
    return true;
}

pub fn record(frn: u64) u64 {
    return frn & 0x0000_FFFF_FFFF_FFFF;
}

pub const Index = struct {
    frn: std.ArrayList(u64) = .empty,
    parent: std.ArrayList(u64) = .empty,
    attrs: std.ArrayList(u32) = .empty,
    name_off: std.ArrayList(u32) = .empty,
    name_len: std.ArrayList(u16) = .empty,
    names: std.ArrayList(u16) = .empty,
    /// MFT 记录号 → 下标（finish 之后有效）
    by_record: []u32 = &.{},

    pub fn deinit(ix: *Index, gpa: Allocator) void {
        ix.frn.deinit(gpa);
        ix.parent.deinit(gpa);
        ix.attrs.deinit(gpa);
        ix.name_off.deinit(gpa);
        ix.name_len.deinit(gpa);
        ix.names.deinit(gpa);
        gpa.free(ix.by_record);
        ix.* = .{};
    }

    pub fn len(ix: *const Index) u32 {
        return @intCast(ix.frn.items.len);
    }

    /// 加一条。元数据文件直接跳过。
    pub fn add(ix: *Index, gpa: Allocator, frn: u64, parent_frn: u64, attrs: u32, nm: []const u16) !void {
        if (record(frn) < first_user_record or record(parent_frn) == extend_record) return;
        if (nm.len == 0 or nm.len > std.math.maxInt(u16)) return;
        try ix.frn.append(gpa, frn);
        try ix.parent.append(gpa, parent_frn);
        try ix.attrs.append(gpa, attrs);
        try ix.name_off.append(gpa, @intCast(ix.names.items.len));
        try ix.name_len.append(gpa, @intCast(nm.len));
        try ix.names.appendSlice(gpa, nm);
    }

    /// 同 add，名字可以不对齐（直接指向 FSCTL 输出缓冲区）。
    pub fn addUnaligned(ix: *Index, gpa: Allocator, frn: u64, parent_frn: u64, attrs: u32, nm: []align(1) const u16) !void {
        if (record(frn) < first_user_record or record(parent_frn) == extend_record) return;
        if (nm.len == 0 or nm.len > std.math.maxInt(u16)) return;
        try ix.frn.append(gpa, frn);
        try ix.parent.append(gpa, parent_frn);
        try ix.attrs.append(gpa, attrs);
        try ix.name_off.append(gpa, @intCast(ix.names.items.len));
        try ix.name_len.append(gpa, @intCast(nm.len));
        const dst = try ix.names.addManyAsSlice(gpa, nm.len);
        for (dst, nm) |*d, c| d.* = c;
    }

    /// 全部加完后建反查表。
    pub fn finish(ix: *Index, gpa: Allocator) !void {
        var max: u64 = root_record;
        for (ix.frn.items) |f| max = @max(max, record(f));
        gpa.free(ix.by_record);
        ix.by_record = try gpa.alloc(u32, @intCast(max + 1));
        @memset(ix.by_record, none);
        for (ix.frn.items, 0..) |f, i| ix.by_record[@intCast(record(f))] = @intCast(i);
    }

    /// 删掉一条（USN 日志里的删除 / 改名前的旧名字）：留下墓碑（名字长度 0），不挪动别的条目。
    pub fn remove(ix: *Index, frn: u64) void {
        const r = record(frn);
        if (r >= ix.by_record.len) return;
        const i = ix.by_record[@intCast(r)];
        if (i == none) return;
        ix.name_len.items[i] = 0;
        ix.by_record[@intCast(r)] = none;
    }

    /// 新建 / 改名后的新名字：已有同一个 FRN、名字和位置都没变就什么也不做，否则替换。
    pub fn upsert(ix: *Index, gpa: Allocator, frn: u64, parent_frn: u64, attrs: u32, nm: []align(1) const u16) !void {
        const r = record(frn);
        if (r < ix.by_record.len) {
            const i = ix.by_record[@intCast(r)];
            if (i != none) {
                if (ix.frn.items[i] == frn and ix.parent.items[i] == parent_frn and eqlUnaligned(ix.name(i), nm)) {
                    ix.attrs.items[i] = attrs;
                    return;
                }
                ix.remove(ix.frn.items[i]);
            }
        }
        const before = ix.len();
        try ix.addUnaligned(gpa, frn, parent_frn, attrs, nm);
        if (ix.len() == before) return; // 元数据，没加
        if (r >= ix.by_record.len) {
            const old = ix.by_record.len;
            const grown = @max(@as(usize, @intCast(r)) + 1, old + old / 4 + 1024);
            ix.by_record = try gpa.realloc(ix.by_record, grown);
            @memset(ix.by_record[old..], none);
        }
        ix.by_record[@intCast(r)] = before;
    }

    pub fn name(ix: *const Index, i: u32) []const u16 {
        return ix.names.items[ix.name_off.items[i]..][0..ix.name_len.items[i]];
    }

    /// 父文件夹的下标；父亲是根目录或不在索引里返回 none。
    pub fn parentOf(ix: *const Index, i: u32) u32 {
        const p = ix.parent.items[i];
        const r = record(p);
        if (r >= ix.by_record.len) return none;
        const j = ix.by_record[@intCast(r)];
        // 序号对不上：父记录已被重用，这条是孤儿
        if (j == none or ix.frn.items[j] != p) return none;
        return j;
    }

    /// `i` 是不是在记录号为 `ancestor_record` 的文件夹里面（任意深度）。根目录（5）包含一切。
    pub fn isUnder(ix: *const Index, i: u32, ancestor_record: u64) bool {
        if (ancestor_record == root_record) return true;
        var cur = i;
        var depth: u32 = 0;
        while (depth < 512) : (depth += 1) {
            if (record(ix.parent.items[cur]) == ancestor_record) return true;
            cur = ix.parentOf(cur);
            if (cur == none) return false;
        }
        return false;
    }

    /// 从根目录起的相对路径（不含盘符和开头的 `\`），写在 `buf` 的末尾，返回那一段。放不下返回 null。
    pub fn relPath(ix: *const Index, buf: []u16, i: u32) ?[]u16 {
        return ix.relPathUnder(buf, i, root_record);
    }

    /// 相对记录号为 `ancestor_record` 的文件夹的路径（同样写在 `buf` 末尾）。`i` 不在它里面返回 null。
    pub fn relPathUnder(ix: *const Index, buf: []u16, i: u32, ancestor_record: u64) ?[]u16 {
        var end = buf.len;
        var cur = i;
        var first = true;
        var depth: u32 = 0;
        while (depth < 512) : (depth += 1) {
            const n = ix.name(cur);
            const need = n.len + @intFromBool(!first);
            if (need > end) return null;
            if (!first) {
                end -= 1;
                buf[end] = '\\';
            }
            end -= n.len;
            @memcpy(buf[end..][0..n.len], n);
            first = false;
            const pr = record(ix.parent.items[cur]);
            if (pr == ancestor_record) return buf[end..];
            if (pr == root_record) return null;
            cur = ix.parentOf(cur);
            if (cur == none) return null; // 孤儿（父目录已删）
        }
        return null;
    }

    /// 在 [start, end) 里找名字匹配、且在 `under` 文件夹里的条目，下标追加到 `out`。
    pub fn searchRange(ix: *const Index, gpa: Allocator, m: *const search.Matcher, under: u64, start: u32, end: u32, out: *std.ArrayList(u32), limit: usize) !void {
        const names = ix.names.items;
        const offs = ix.name_off.items;
        const lens = ix.name_len.items;
        var i = start;
        while (i < end) : (i += 1) {
            if (lens[i] == 0) continue; // 墓碑
            if (!m.matchesName(names[offs[i]..][0..lens[i]], ix.attrs.items[i] & 0x10 != 0)) continue;
            if (!ix.isUnder(i, under)) continue;
            try out.append(gpa, i);
            if (out.items.len >= limit) return;
        }
    }
};

const t = std.testing;
const L = std.unicode.utf8ToUtf16LeStringLiteral;

test "paths, ancestry, search" {
    var ix: Index = .{};
    defer ix.deinit(t.allocator);
    const seq: u64 = 1 << 48;
    // 根(5) ─ Users(30) ─ me(31) ─ notes.txt(40)
    //       └ Windows(32) ─ notepad.exe(41)
    try ix.add(t.allocator, 3, 5, 0, L("$Volume")); // 元数据，跳过
    try ix.add(t.allocator, 30 | seq, 5 | seq, 0x10, L("Users"));
    try ix.add(t.allocator, 31 | seq, 30 | seq, 0x10, L("me"));
    try ix.add(t.allocator, 32 | seq, 5 | seq, 0x10, L("Windows"));
    try ix.add(t.allocator, 40 | seq, 31 | seq, 0x20, L("notes.txt"));
    try ix.add(t.allocator, 41 | seq, 32 | seq, 0x20, L("notepad.exe"));
    // 父记录被重用过（序号对不上）：孤儿
    try ix.add(t.allocator, 42 | seq, 31 | (2 << 48), 0x20, L("orphan.txt"));
    try ix.finish(t.allocator);
    try t.expectEqual(@as(u32, 6), ix.len());

    var buf: [64]u16 = undefined;
    try t.expectEqualSlices(u16, L("Users\\me\\notes.txt"), ix.relPath(&buf, 3).?);
    try t.expectEqualSlices(u16, L("Windows"), ix.relPath(&buf, 2).?);
    try t.expect(ix.relPath(&buf, 5) == null);
    try t.expect(ix.relPath(buf[0..5], 3) == null);

    try t.expectEqualSlices(u16, L("me\\notes.txt"), ix.relPathUnder(&buf, 3, 30).?);
    try t.expect(ix.relPathUnder(&buf, 4, 30) == null);
    try t.expect(ix.isUnder(3, 30));
    try t.expect(!ix.isUnder(3, 32));
    try t.expect(ix.isUnder(4, root_record));

    var m = (try search.Matcher.init(t.allocator, L("note"))).?;
    defer m.deinit(t.allocator);
    var out: std.ArrayList(u32) = .empty;
    defer out.deinit(t.allocator);
    try ix.searchRange(t.allocator, &m, root_record, 0, ix.len(), &out, 100);
    try t.expectEqualSlices(u32, &.{ 3, 4 }, out.items);
    out.clearRetainingCapacity();
    try ix.searchRange(t.allocator, &m, 30, 0, ix.len(), &out, 100);
    try t.expectEqualSlices(u32, &.{3}, out.items);
}

/// 多线程搜索整个索引，结果按下标排好（和单线程顺序一致）。`threads` 为 0 时按 CPU 核数。
pub fn searchParallel(ix: *const Index, gpa: Allocator, m: *const search.Matcher, under: u64, limit: usize, threads: usize) ![]u32 {
    const n_cpu = if (threads != 0) threads else std.Thread.getCpuCount() catch 4;
    const n: u32 = @intCast(@max(1, @min(n_cpu, 64)));
    const total = ix.len();
    const Part = struct {
        out: std.ArrayList(u32) = .empty,
        err: ?anyerror = null,
        fn run(p: *@This(), ix_: *const Index, gpa_: Allocator, m_: *const search.Matcher, under_: u64, s: u32, e: u32, lim: usize) void {
            ix_.searchRange(gpa_, m_, under_, s, e, &p.out, lim) catch |err| {
                p.err = err;
            };
        }
    };
    var parts: [64]Part = @splat(.{});
    defer for (parts[0..n]) |*p| p.out.deinit(gpa);
    var handles: [64]?std.Thread = @splat(null);
    const chunk = (total + n - 1) / n;
    for (0..n) |k| {
        const s: u32 = @intCast(@min(total, k * chunk));
        const e: u32 = @intCast(@min(total, (k + 1) * chunk));
        if (k == 0 or n == 1) continue; // 第一段在当前线程做
        handles[k] = std.Thread.spawn(.{}, Part.run, .{ &parts[k], ix, gpa, m, under, s, e, limit }) catch null;
        if (handles[k] == null) Part.run(&parts[k], ix, gpa, m, under, s, e, limit);
    }
    Part.run(&parts[0], ix, gpa, m, under, 0, @intCast(@min(total, chunk)), limit);
    for (handles[0..n]) |h| if (h) |th| th.join();
    var count: usize = 0;
    for (parts[0..n]) |*p| {
        if (p.err) |e| return e;
        count += p.out.items.len;
    }
    const out = try gpa.alloc(u32, @min(count, limit));
    var w: usize = 0;
    for (parts[0..n]) |*p| {
        const k = @min(p.out.items.len, out.len - w);
        @memcpy(out[w..][0..k], p.out.items[0..k]);
        w += k;
    }
    return out;
}

test "parallel search matches single-threaded" {
    var ix: Index = .{};
    defer ix.deinit(t.allocator);
    var nb: [32]u8 = undefined;
    var wb: [32]u16 = undefined;
    for (0..1000) |k| {
        const s = try std.fmt.bufPrint(&nb, "file{d}.{s}", .{ k, if (k % 3 == 0) "txt" else "dat" });
        const w = try std.unicode.utf8ToUtf16Le(&wb, s);
        try ix.add(t.allocator, 100 + k, root_record, 0x20, wb[0..w]);
    }
    try ix.finish(t.allocator);
    var m = (try search.Matcher.init(t.allocator, L("*.txt"))).?;
    defer m.deinit(t.allocator);
    const a = try searchParallel(&ix, t.allocator, &m, root_record, 100000, 1);
    defer t.allocator.free(a);
    const b = try searchParallel(&ix, t.allocator, &m, root_record, 100000, 7);
    defer t.allocator.free(b);
    try t.expectEqual(@as(usize, 334), a.len);
    try t.expectEqualSlices(u32, a, b);
}

test "remove and upsert" {
    var ix: Index = .{};
    defer ix.deinit(t.allocator);
    try ix.add(t.allocator, 30, root_record, 0x10, L("dir"));
    try ix.add(t.allocator, 40, 30, 0x20, L("a.txt"));
    try ix.finish(t.allocator);
    var m = (try search.Matcher.init(t.allocator, L("*.txt"))).?;
    defer m.deinit(t.allocator);
    var out: std.ArrayList(u32) = .empty;
    defer out.deinit(t.allocator);

    ix.remove(40);
    try ix.searchRange(t.allocator, &m, root_record, 0, ix.len(), &out, 100);
    try t.expectEqual(@as(usize, 0), out.items.len);

    // 新记录号超出原来的反查表：要扩容
    try ix.upsert(t.allocator, 5000, 30, 0x20, L("b.txt"));
    try ix.upsert(t.allocator, 5000, 30, 0x20, L("b.txt")); // 重复的不再加
    try t.expectEqual(@as(u32, 3), ix.len());
    // 改名：替换
    try ix.upsert(t.allocator, 5000, 30, 0x20, L("c.txt"));
    try ix.searchRange(t.allocator, &m, 30, 0, ix.len(), &out, 100);
    try t.expectEqual(@as(usize, 1), out.items.len);
    var buf: [32]u16 = undefined;
    try t.expectEqualSlices(u16, L("dir\\c.txt"), ix.relPath(&buf, out.items[0]).?);
}
