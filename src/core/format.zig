//! 只为“可见行”生成显示文本，直接写进调用方的栈缓冲区（UTF-16），不分配内存。

const std = @import("std");

/// ASCII → UTF-16，原地加宽。
fn widen(dst: []u16, ascii: []const u8) []u16 {
    for (dst[0..ascii.len], ascii) |*d, c| d.* = c;
    return dst[0..ascii.len];
}

/// 千位分隔：1234567 -> "1,234,567"
pub fn writeGrouped(out: []u8, v: u64) []u8 {
    var tmp: [32]u8 = undefined;
    const digits = std.fmt.bufPrint(&tmp, "{d}", .{v}) catch unreachable;
    var n: usize = 0;
    for (digits, 0..) |c, i| {
        if (i != 0 and (digits.len - i) % 3 == 0) {
            out[n] = ',';
            n += 1;
        }
        out[n] = c;
        n += 1;
    }
    return out[0..n];
}

/// 资源管理器“大小”列的格式：按 KB 向上取整并加千位分隔，例如 "1,234 KB"；0 字节显示 "0 KB"。
pub fn sizeColumn(buf: *[40]u16, bytes: u64) []u16 {
    const kb = bytes / 1024 + @intFromBool(bytes % 1024 != 0);
    var tmp: [40]u8 = undefined;
    const g = writeGrouped(&tmp, kb);
    @memcpy(tmp[g.len..][0..3], " KB");
    return widen(buf, tmp[0 .. g.len + 3]);
}

/// 状态栏用的紧凑格式："512 B"、"12.3 MB"、"1.02 TB"。
pub fn sizeHuman(buf: *[40]u16, bytes: u64) []u16 {
    const units = [_][]const u8{ "B", "KB", "MB", "GB", "TB", "PB", "EB" };
    var tmp: [40]u8 = undefined;
    if (bytes < 1024) {
        return widen(buf, std.fmt.bufPrint(&tmp, "{d} B", .{bytes}) catch unreachable);
    }
    var v: f64 = @floatFromInt(bytes);
    var u: usize = 0;
    while (v >= 1024 and u + 1 < units.len) : (u += 1) v /= 1024;
    const s = if (v < 10)
        std.fmt.bufPrint(&tmp, "{d:.2} {s}", .{ v, units[u] })
    else if (v < 100)
        std.fmt.bufPrint(&tmp, "{d:.1} {s}", .{ v, units[u] })
    else
        std.fmt.bufPrint(&tmp, "{d:.0} {s}", .{ v, units[u] });
    return widen(buf, s catch unreachable);
}

pub const DateTime = struct { year: u16, month: u8, day: u8, hour: u8, minute: u8 };

/// "2026-12-01 14:40"（ISO 风格，不依赖区域设置，固定宽度便于对齐）。
pub fn dateTime(buf: *[40]u16, dt: DateTime) []u16 {
    var tmp: [40]u8 = undefined;
    const s = std.fmt.bufPrint(&tmp, "{d:0>4}-{d:0>2}-{d:0>2} {d:0>2}:{d:0>2}", .{
        dt.year, dt.month, dt.day, dt.hour, dt.minute,
    }) catch unreachable;
    return widen(buf, s);
}

/// 不经过系统调用的 UTC 换算（FILETIME 刻度 → 年月日时分），用于测试和时区查询失败时的兜底。
pub fn fileTimeToUtc(ft: i64) ?DateTime {
    // 1601-01-01 到 1970-01-01 的 100ns 刻度数
    const epoch_diff: i64 = 116_444_736_000_000_000;
    if (ft < epoch_diff) return null;
    const unix_secs: u64 = @intCast(@divFloor(ft - epoch_diff, 10_000_000));
    const es: std.time.epoch.EpochSeconds = .{ .secs = unix_secs };
    const day = es.getEpochDay().calculateYearDay();
    const md = day.calculateMonthDay();
    const ds = es.getDaySeconds();
    return .{
        .year = day.year,
        .month = md.month.numeric(),
        .day = @as(u8, md.day_index) + 1,
        .hour = ds.getHoursIntoDay(),
        .minute = ds.getMinutesIntoHour(),
    };
}

// ---------------------------------------------------------------- tests

const L = std.unicode.utf8ToUtf16LeStringLiteral;
const t = std.testing;

test "sizeColumn" {
    var b: [40]u16 = undefined;
    try t.expectEqualSlices(u16, L("0 KB"), sizeColumn(&b, 0));
    try t.expectEqualSlices(u16, L("1 KB"), sizeColumn(&b, 1));
    try t.expectEqualSlices(u16, L("1 KB"), sizeColumn(&b, 1024));
    try t.expectEqualSlices(u16, L("2 KB"), sizeColumn(&b, 1025));
    try t.expectEqualSlices(u16, L("1,206 KB"), sizeColumn(&b, 1_234_567));
    try t.expectEqualSlices(u16, L("18,014,398,509,481,984 KB"), sizeColumn(&b, std.math.maxInt(u64)));
}

test "sizeHuman" {
    var b: [40]u16 = undefined;
    try t.expectEqualSlices(u16, L("512 B"), sizeHuman(&b, 512));
    try t.expectEqualSlices(u16, L("1.00 KB"), sizeHuman(&b, 1024));
    try t.expectEqualSlices(u16, L("12.3 MB"), sizeHuman(&b, 12_900_000));
    try t.expectEqualSlices(u16, L("16.0 EB"), sizeHuman(&b, std.math.maxInt(u64)));
}

test "fileTimeToUtc + dateTime" {
    var b: [40]u16 = undefined;
    const unix: i64 = 1_796_143_238; // date -u -d @1796143238 → 2026-12-01 16:40:38 UTC
    const ft = unix * 10_000_000 + 116_444_736_000_000_000;
    try t.expectEqualSlices(u16, L("2026-12-01 16:40"), dateTime(&b, fileTimeToUtc(ft).?));
    try t.expect(fileTimeToUtc(0) == null);
}
