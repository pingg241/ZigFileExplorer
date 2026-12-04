//! 分组（资源管理器“分组依据”：名称 / 修改日期 / 类型 / 大小）里和平台无关的部分。
//!
//! 做法：先照常排序（`entries.List.sort`），再给每一行算一个“组号”，按组号做一遍**计数排序**
//! （稳定、O(n)，组号只有几十个以内），于是组内保持原来的排序，组按组号从小到大排。
//! 每组记下在 `order` 里的起止位置。组的名字由界面层给（类型名、大小档位要问系统）。

const std = @import("std");
const i18n = @import("i18n.zig");
const pinyin = @import("pinyin.zig");
const natural = @import("natural.zig");
const Allocator = std.mem.Allocator;
const L = std.unicode.utf8ToUtf16LeStringLiteral;

pub const Key = enum(u8) {
    none,
    name,
    modified,
    type,
    size,
    created,
    accessed,
    // 属性列（尺寸、时长、作者、标题、标记）：值在后台读（ui/propcols.zig）
    dimensions,
    duration,
    authors,
    title,
    tags,
    rating,
    /// 主文件夹的“快速访问 / 最近使用的文件”（只在主文件夹里有）
    section,
    /// 按修改日期的年月分组（“2026年11月”，新的在前；图库默认这样分）
    month,

    pub fn label(k: Key) []const u8 {
        return switch (k) {
            .none => i18n.t("（无）"),
            .name => i18n.t("名称"),
            .modified => i18n.t("修改日期"),
            .type => i18n.t("类型"),
            .size => i18n.t("大小"),
            .created => i18n.t("创建日期"),
            .accessed => i18n.t("访问日期"),
            .dimensions => i18n.t("尺寸"),
            .duration => i18n.t("时长"),
            .authors => i18n.t("作者"),
            .title => i18n.t("标题"),
            .tags => i18n.t("标记"),
            .rating => i18n.t("分级"),
            .section => i18n.t("位置"),
            .month => i18n.t("月份"),
        };
    }

    /// 是不是按属性列分组（值要后台读）。
    pub fn isProp(k: Key) bool {
        return @backingInt(k) >= @backingInt(Key.dimensions) and @backingInt(k) <= @backingInt(Key.rating);
    }
};

/// FILETIME（UTC，100 ns）加上本地时区偏移 `bias` 之后所在的年月：year * 12 + (month - 1)。1970 年以前的都算 1970 年 1 月。
pub fn monthOf(ft: i64, bias: i64) u32 {
    const unix_100ns = ft + bias - 116_444_736_000_000_000;
    if (unix_100ns <= 0) return 1970 * 12;
    const es: std.time.epoch.EpochSeconds = .{ .secs = @intCast(@divTrunc(unix_100ns, 10_000_000)) };
    const yd = es.getEpochDay().calculateYearDay();
    const md = yd.calculateMonthDay();
    return @as(u32, yd.year) * 12 + (@as(u32, md.month.numeric()) - 1);
}

/// 年月组的名字（“2026年11月”）。
pub fn monthLabel(ym: u32, buf: []u16) []const u16 {
    var b8: [32]u8 = undefined;
    const s = i18n.bufPrint(&b8, "{d}年{d}月", .{ ym / 12, ym % 12 + 1 }) catch return &.{};
    const n = std.unicode.utf8ToUtf16Le(buf, s) catch return &.{};
    return buf[0..n];
}

test "按年月分组" {
    // 2026-11-30 23:30 UTC：东八区（bias = +8 小时）已经是 12 月 1 日
    const ft: i64 = (1_796_081_400) * 10_000_000 + 116_444_736_000_000_000;
    try std.testing.expectEqual(@as(u32, 2026 * 12 + 10), monthOf(ft, 0));
    try std.testing.expectEqual(@as(u32, 2026 * 12 + 11), monthOf(ft, 8 * 36_000_000_000));
    try std.testing.expectEqual(@as(u32, 1970 * 12), monthOf(0, 0));
    var b: [16]u16 = undefined;
    try std.testing.expectEqualSlices(u16, L("2026年12月"), monthLabel(2026 * 12 + 11, &b));
}

/// 按“不同的值”分组时每一项的值：`num` 先比（尺寸 = 像素数），再按 `text` 自然顺序比。
/// `has` 为假的（没有这个属性）归到最后一组“未指定”。
pub const Value = struct {
    has: bool,
    num: u64 = 0,
    text: []const u16 = &.{},
};

/// 每个不同的值一组，组号按值从小到大排，没有值的组号最大。返回组的个数（`ranks` 填好）。
/// 不同的值超过 u16 能表示的个数时返回 null。
pub fn distinctRanks(gpa: Allocator, vals: []const Value, ranks: []u16) Allocator.Error!?usize {
    std.debug.assert(vals.len == ranks.len);
    const Ctx = struct {
        pub fn hash(_: @This(), v: Value) u64 {
            return std.hash.Wyhash.hash(v.num, std.mem.sliceAsBytes(v.text));
        }
        pub fn eql(_: @This(), a: Value, b: Value) bool {
            return a.num == b.num and std.mem.eql(u16, a.text, b.text);
        }
    };
    var map: std.HashMapUnmanaged(Value, u32, Ctx, 80) = .empty;
    defer map.deinit(gpa);
    var uniq: std.ArrayList(Value) = .empty;
    defer uniq.deinit(gpa);
    var any_missing = false;
    for (vals, ranks) |v, *r| {
        if (!v.has) {
            any_missing = true;
            continue;
        }
        const gop = try map.getOrPut(gpa, v);
        if (!gop.found_existing) {
            if (uniq.items.len >= std.math.maxInt(u16) - 1) return null;
            gop.value_ptr.* = @intCast(uniq.items.len);
            try uniq.append(gpa, v);
        }
        r.* = @intCast(gop.value_ptr.*);
    }
    // 临时编号 → 按值排好的编号
    const perm = try gpa.alloc(u16, uniq.items.len);
    defer gpa.free(perm);
    for (perm, 0..) |*q, i| q.* = @intCast(i);
    std.mem.sort(u16, perm, uniq.items, struct {
        fn lt(us: []const Value, a: u16, b: u16) bool {
            if (us[a].num != us[b].num) return us[a].num < us[b].num;
            return natural.compare(us[a].text, us[b].text) == .lt;
        }
    }.lt);
    const final = try gpa.alloc(u16, uniq.items.len);
    defer gpa.free(final);
    for (perm, 0..) |old, new| final[old] = @intCast(new);
    const missing: u16 = @intCast(uniq.items.len);
    for (vals, ranks) |v, *r| r.* = if (v.has) final[r.*] else missing;
    return uniq.items.len + @intFromBool(any_missing);
}

/// 一组：`order[start..start+count]`，组号 `rank`（界面据此取名字）。
pub const Group = struct {
    start: u32,
    count: u32,
    rank: u16,
};

/// 按 `ranks`（和 `order` 一一对应，即第 row 行的组号）把 `order` 稳定地重排，组号小的在前，
/// 返回各组（追加到 `out`）。`ranks` 会被一起重排。组号必须小于 `n_ranks`。
pub fn regroup(gpa: Allocator, order: []u32, ranks: []u16, n_ranks: usize, out: *std.ArrayList(Group)) Allocator.Error!void {
    std.debug.assert(order.len == ranks.len);
    out.clearRetainingCapacity();
    if (order.len == 0) return;
    const counts = try gpa.alloc(u32, n_ranks);
    defer gpa.free(counts);
    @memset(counts, 0);
    for (ranks) |r| counts[r] += 1;
    // 只有一组：不用搬
    var nonzero: usize = 0;
    for (counts) |c| {
        if (c != 0) nonzero += 1;
    }
    if (nonzero > 1) {
        const pos = try gpa.alloc(u32, n_ranks);
        defer gpa.free(pos);
        var acc: u32 = 0;
        for (counts, pos) |c, *p| {
            p.* = acc;
            acc += c;
        }
        const tmp = try gpa.alloc(u32, order.len);
        defer gpa.free(tmp);
        const tmp_r = try gpa.alloc(u16, order.len);
        defer gpa.free(tmp_r);
        for (order, ranks) |o, r| {
            tmp[pos[r]] = o;
            tmp_r[pos[r]] = r;
            pos[r] += 1;
        }
        @memcpy(order, tmp);
        @memcpy(ranks, tmp_r);
    }
    try out.ensureTotalCapacity(gpa, nonzero);
    var start: u32 = 0;
    for (counts, 0..) |c, r| {
        if (c == 0) continue;
        out.appendAssumeCapacity(.{ .start = start, .count = c, .rank = @intCast(r) });
        start += c;
    }
}

// ---------------------------------------------------------------- 名称

/// 名称分组：0 = “0–9”，1..26 = A–Z（汉字按拼音首字母），27 = 其他。
pub const name_ranks = 28;

pub fn nameRank(name: []const u16) u16 {
    if (name.len == 0) return 27;
    const c = name[0];
    if (c >= '0' and c <= '9') return 0;
    if (c >= 'A' and c <= 'Z') return 1 + (c - 'A');
    if (c >= 'a' and c <= 'z') return 1 + (c - 'a');
    // 全角字母、数字
    if (c >= 0xFF10 and c <= 0xFF19) return 0;
    if (c >= 0xFF21 and c <= 0xFF3A) return 1 + (c - 0xFF21);
    if (c >= 0xFF41 and c <= 0xFF5A) return 1 + (c - 0xFF41);
    if (pinyin.initial(c)) |l| return 1 + (l - 'A');
    return 27;
}

pub fn nameLabel(rank: u16, buf: *[8]u16) []const u16 {
    if (rank == 0) return L("0 - 9");
    if (rank == 27) return L("其他");
    buf[0] = 'A' + (rank - 1);
    return buf[0..1];
}

// ---------------------------------------------------------------- 修改日期

/// 修改日期分组，按资源管理器的相对日期：越近越靠前。
pub const DateRank = enum(u16) {
    future,
    today,
    yesterday,
    this_week,
    last_week,
    this_month,
    last_month,
    this_year,
    long_ago,

    pub fn label(r: DateRank) []const u8 {
        return switch (r) {
            .future => i18n.t("将来"),
            .today => i18n.t("今天"),
            .yesterday => i18n.t("昨天"),
            .this_week => i18n.t("本周早些时候"),
            .last_week => i18n.t("上周"),
            .this_month => i18n.t("本月早些时候"),
            .last_month => i18n.t("上个月"),
            .this_year => i18n.t("今年早些时候"),
            .long_ago => i18n.t("很久以前"),
        };
    }
};
pub const date_ranks = @typeInfo(DateRank).@"enum".field_names.len;

const ticks_per_day: i64 = 864_000_000_000; // FILETIME 刻度（100 ns）
/// 1601-01-01 到 1970-01-01 的天数
const days_1601_to_1970: i64 = 134774;

/// 当前时刻的“本地日历”，算一次给每个文件用。
pub const Today = struct {
    /// 本地时间 = UTC + bias（FILETIME 刻度；北京时间 bias = +8 小时）
    bias: i64,
    today: i64,
    week_start: i64,
    month_start: i64,
    last_month_start: i64,
    year_start: i64,

    /// `now_utc`：当前 UTC 的 FILETIME；`bias`：同上；`first_dow`：一周从星期几开始（0 = 星期一 … 6 = 星期日）。
    pub fn init(now_utc: i64, bias: i64, first_dow: u3) Today {
        const today = @divFloor(now_utc + bias, ticks_per_day);
        // 1601-01-01 是星期一
        const dow = @mod(today, 7);
        const week_start = today - @mod(dow - first_dow, 7);
        const ed: std.time.epoch.EpochDay = .{ .day = @intCast(@max(0, today - days_1601_to_1970)) };
        const yd = ed.calculateYearDay();
        const md = yd.calculateMonthDay();
        const month_start = today - md.day_index;
        const year_start = today - yd.day;
        // 上个月 1 号：本月 1 号的前一天所在月的 1 号
        const prev_last = month_start - 1;
        const ped: std.time.epoch.EpochDay = .{ .day = @intCast(@max(0, prev_last - days_1601_to_1970)) };
        const pmd = ped.calculateYearDay().calculateMonthDay();
        return .{
            .bias = bias,
            .today = today,
            .week_start = week_start,
            .month_start = month_start,
            .last_month_start = prev_last - pmd.day_index,
            .year_start = year_start,
        };
    }

    pub fn rank(td: Today, mtime_utc: i64) DateRank {
        const d = @divFloor(mtime_utc + td.bias, ticks_per_day);
        if (d > td.today) return .future;
        if (d == td.today) return .today;
        if (d == td.today - 1) return .yesterday;
        if (d >= td.week_start) return .this_week;
        if (d >= td.week_start - 7) return .last_week;
        if (d >= td.month_start) return .this_month;
        if (d >= td.last_month_start) return .last_month;
        if (d >= td.year_start) return .this_year;
        return .long_ago;
    }
};

// ---------------------------------------------------------------- 大小

/// 大小档位（系统属性 System.Size 的分组区间，由平台层读出来；读不到时用 `default_size_ranges`）。
pub const SizeRange = struct {
    /// 大于等于它就进这一档（第一档通常是 0：空）
    min: u64,
    /// 只收正好等于 min 的（“空 (0 KB)”这种）
    exact: bool = false,
    label: []const u16,
};

/// 读不到系统定义时的档位：Windows 7 起“大小”筛选的 7 档（windowsloop.com 的整理：
/// 空 0、极小 0–16 KB、小 16 KB–1 MB、中 1–128 MB、大 128 MB–1 GB、特大 1–4 GB、巨大 4 GB 以上）。
pub const default_size_ranges = blk: {
    @setEvalBranchQuota(20000);
    break :blk [_]SizeRange{
        .{ .min = 0, .exact = true, .label = L("空 (0 KB)") },
        .{ .min = 0, .label = L("极小 (0 - 16 KB)") },
        .{ .min = 16 * 1024, .label = L("小 (16 KB - 1 MB)") },
        .{ .min = 1024 * 1024, .label = L("中 (1 - 128 MB)") },
        .{ .min = 128 * 1024 * 1024, .label = L("大 (128 MB - 1 GB)") },
        .{ .min = 1024 * 1024 * 1024, .label = L("特大 (1 - 4 GB)") },
        .{ .min = 4 * 1024 * 1024 * 1024, .label = L("巨大 (> 4 GB)") },
    };
};

/// 大小 → 档位下标（`ranges` 按 min 从小到大，exact 的排在同 min 的普通档前面）。
pub fn sizeRank(ranges: []const SizeRange, size: u64) u16 {
    var best: u16 = 0;
    for (ranges, 0..) |r, i| {
        if (r.exact) {
            if (size == r.min) return @intCast(i);
            continue;
        }
        if (size >= r.min) best = @intCast(i);
    }
    return best;
}

// ---------------------------------------------------------------- tests

const t = std.testing;

test "计数排序：稳定，组按组号排" {
    var order = [_]u32{ 10, 11, 12, 13, 14, 15 };
    var ranks = [_]u16{ 2, 0, 2, 1, 0, 2 };
    var groups: std.ArrayList(Group) = .empty;
    defer groups.deinit(t.allocator);
    try regroup(t.allocator, &order, &ranks, 3, &groups);
    try t.expectEqualSlices(u32, &.{ 11, 14, 13, 10, 12, 15 }, &order);
    try t.expectEqual(@as(usize, 3), groups.items.len);
    try t.expectEqual(Group{ .start = 0, .count = 2, .rank = 0 }, groups.items[0]);
    try t.expectEqual(Group{ .start = 2, .count = 1, .rank = 1 }, groups.items[1]);
    try t.expectEqual(Group{ .start = 3, .count = 3, .rank = 2 }, groups.items[2]);
}

test "名称分组：数字、字母不分大小写、汉字按拼音首字母" {
    try t.expectEqual(@as(u16, 0), nameRank(L("2024 report")));
    try t.expectEqual(@as(u16, 1), nameRank(L("apple")));
    try t.expectEqual(@as(u16, 1), nameRank(L("Apple")));
    try t.expectEqual(@as(u16, 23), nameRank(L("我的文件"))); // W
    try t.expectEqual(@as(u16, 27), nameRank(L("_tmp")));
    var b: [8]u16 = undefined;
    try t.expectEqualSlices(u16, L("W"), nameLabel(23, &b));
}

test "修改日期分组" {
    // 2026-12-02（星期三）10:00 北京时间；一周从星期一开始
    const day = ticks_per_day;
    const hour = day / 24;
    const bias: i64 = 8 * hour;
    // 2026-12-02 00:00 UTC 的 FILETIME：1601 → 1970 的天数 + 1970 → 2026-12-02 的天数
    const d2026_12_02: i64 = days_1601_to_1970 + 20789;
    const now = d2026_12_02 * day + 2 * hour; // UTC 02:00 = 北京 10:00
    const td = Today.init(now, bias, 0);
    try t.expectEqual(@as(i64, 2), @mod(td.today, 7)); // 星期三
    const at = struct {
        fn f(d: i64, h: i64) i64 {
            return d * ticks_per_day + h * (ticks_per_day / 24) - 8 * (ticks_per_day / 24);
        }
    }.f; // 北京时间 d 天 h 点
    try t.expectEqual(DateRank.today, td.rank(at(d2026_12_02, 1)));
    try t.expectEqual(DateRank.today, td.rank(at(d2026_12_02, 0))); // 北京时间 0 点（UTC 前一天 16 点）
    try t.expectEqual(DateRank.yesterday, td.rank(at(d2026_12_02 - 1, 23)));
    try t.expectEqual(DateRank.this_week, td.rank(at(d2026_12_02 - 2, 9))); // 11-30 星期一
    try t.expectEqual(DateRank.last_week, td.rank(at(d2026_12_02 - 3, 9))); // 11-29 星期日
    try t.expectEqual(DateRank.future, td.rank(at(d2026_12_02 + 1, 0)));
    try t.expectEqual(DateRank.last_month, td.rank(at(d2026_12_02 - 20, 0))); // 11-12
    try t.expectEqual(DateRank.this_year, td.rank(at(d2026_12_02 - 100, 0)));
    try t.expectEqual(DateRank.long_ago, td.rank(at(d2026_12_02 - 400, 0)));
    // 一周从星期日开始时，11-29 星期日就是本周
    const td_sun = Today.init(now, bias, 6);
    try t.expectEqual(DateRank.this_week, td_sun.rank(at(d2026_12_02 - 3, 9)));
    // 2026-12-20（星期日）：上周是 12-07..12-13，12-03 是本月早些时候，11-30 是上个月
    const td20 = Today.init(now + 18 * day, bias, 0);
    try t.expectEqual(DateRank.last_week, td20.rank(at(d2026_12_02 + 6, 0)));
    try t.expectEqual(DateRank.this_month, td20.rank(at(d2026_12_02 + 1, 0)));
    try t.expectEqual(DateRank.last_month, td20.rank(at(d2026_12_02 - 2, 0)));
}

test "大小档位" {
    const r = &default_size_ranges;
    try t.expectEqual(@as(u16, 0), sizeRank(r, 0));
    try t.expectEqual(@as(u16, 1), sizeRank(r, 1));
    try t.expectEqual(@as(u16, 2), sizeRank(r, 16 * 1024));
    try t.expectEqual(@as(u16, 6), sizeRank(r, 5 << 30));
}

test "按不同的值分组" {
    const gpa = std.testing.allocator;
    const vals = [_]Value{
        .{ .has = true, .text = L("张三") },
        .{ .has = false },
        .{ .has = true, .text = L("b10") },
        .{ .has = true, .text = L("b2") },
        .{ .has = true, .text = L("张三") },
        .{ .has = true, .num = 5, .text = L("a") },
    };
    var ranks: [vals.len]u16 = undefined;
    const n = (try distinctRanks(gpa, &vals, &ranks)).?;
    try std.testing.expectEqual(@as(usize, 5), n);
    // num 为 0 的按自然顺序：b2 < b10 < 张三；num = 5 的排在它们后面；没有值的最后
    try std.testing.expectEqualSlices(u16, &.{ 2, 4, 1, 0, 2, 3 }, &ranks);
}
