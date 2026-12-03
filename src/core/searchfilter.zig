//! 搜索框里的属性筛选（和资源管理器的 `size:` `datemodified:` `ext:` `kind:` 写法一样，另外认中文的键名）：
//!
//!   size:>10MB   size:<500KB   size:>=1GB   size:10MB..100MB   size:empty      大小:>1G
//!   datemodified:today / yesterday / thisweek / lastweek / thismonth / lastmonth / thisyear / lastyear
//!   datemodified:>2026-01-01   modified:<=2026/3/31   修改日期:2026-03   date:2025..2026-06   修改日期:本周
//!   ext:pdf   ext:.jpg;png;gif   扩展名:docx
//!   kind:folder / file / picture / video / music / document / archive / program / code   类型:图片
//!
//! 规则：
//!   * 键和值之间不能有空格；值里要有空格就用引号（`datemodified:"this week"`）。
//!   * 大小按 1024 进位（KB = 1024 字节，和资源管理器显示的一致）；单位可写 B / KB / MB / GB / TB 或 K / M / G / T。
//!     只写一个值（`size:10MB`）表示“在这个单位的这一格里”，即 [10 MB, 11 MB)。
//!     文件夹没有大小，加了大小条件就只剩文件（资源管理器也是这样）。
//!   * 日期按本机时区的日历日算；`>日期` 是那天之后，`>=日期` 含那天；只写年或年-月就是整年 / 整月。
//!     周从星期一开始。日期一律按 年-月-日 写，不随区域设置变（避免 1/2 是一月二日还是二月一日的歧义）。
//!   * 看不懂的值不当成筛选，按普通文件名关键词处理（不会悄悄丢掉一个词）。
//! 参考（关键词名字和比较写法）：
//!   https://geekrewind.com/file-explorer-search-filters-every-kind-size-and-date-keyword-in-windows-11/
//!   https://winaero.com/find-large-files-windows-10
//! 资源管理器的 size:tiny / small / … 这些命名区间，各个资料给的范围互相矛盾（1809 前后定义不同），这里不支持，
//! 只支持明确的数值比较和 size:empty。

const std = @import("std");
const filetype = @import("filetype.zig");

const L = std.unicode.utf8ToUtf16LeStringLiteral;

pub const ticks_per_day: i64 = 864_000_000_000;
/// 1601-01-01 到 1970-01-01 的天数
const days_1601_to_1970: i64 = 134774;

pub const max_exts = 8;

/// “现在”和本地时区：local = utc + bias（都是 FILETIME 刻度，100 ns）。
pub const Clock = struct {
    now: i64 = 0,
    bias: i64 = 0,
};

pub const Filter = struct {
    /// true = 只要文件夹，false = 只要文件
    dir: ?bool = null,
    /// filetype.Kind 的位集合
    kinds: u16 = 0,
    exts: [max_exts][]const u16 = undefined,
    n_ext: usize = 0,
    has_size: bool = false,
    size_lo: u64 = 0,
    /// 含
    size_hi: u64 = std.math.maxInt(u64),
    has_time: bool = false,
    t_lo: i64 = std.math.minInt(i64),
    /// 不含
    t_hi: i64 = std.math.maxInt(i64),
    /// `content:` 要在文件内容里找的文字（原样大小写，search.Matcher 填）；空 = 不按内容筛
    content: []const u16 = &.{},

    pub fn active(f: *const Filter) bool {
        return f.dir != null or f.kinds != 0 or f.n_ext != 0 or f.has_size or f.has_time or f.content.len > 0;
    }

    /// 需要大小或修改时间才能判断（MFT 索引里没有这两样，要另外查）。
    pub fn needsMeta(f: *const Filter) bool {
        return f.has_size or f.has_time;
    }

    /// 只看名字和是不是文件夹就能判断的部分。
    pub fn okName(f: *const Filter, name: []align(1) const u16, is_dir: bool) bool {
        return f.okDir(is_dir) and f.okNameText(name);
    }

    /// okName 里只看“是不是文件夹”的那一半。
    pub fn okDir(f: *const Filter, is_dir: bool) bool {
        if (f.dir) |d| if (d != is_dir) return false;
        if (f.n_ext > 0 or f.kinds != 0 or f.has_size or f.content.len > 0) if (is_dir) return false;
        return true;
    }

    /// okName 里只看名字的那一半（整卷索引按不重复的名字先算一遍，再逐条看是不是文件夹）。
    pub fn okNameText(f: *const Filter, name: []align(1) const u16) bool {
        if (f.n_ext > 0) {
            const ext = extOf(name);
            var hit = false;
            for (f.exts[0..f.n_ext]) |e| {
                if (eqlFold(ext, e)) {
                    hit = true;
                    break;
                }
            }
            if (!hit) return false;
        }
        if (f.kinds != 0) {
            var buf: [64]u16 = undefined;
            const n = @min(name.len, buf.len);
            // classify 只看扩展名，取名字的末尾就够了
            for (buf[0..n], name[name.len - n ..]) |*d, s| d.* = s;
            const k = filetype.classify(buf[0..n]);
            if (f.kinds & bit(k) == 0) return false;
        }
        return true;
    }

    pub fn okMeta(f: *const Filter, is_dir: bool, size: u64, mtime: i64) bool {
        if (f.has_size and (is_dir or size < f.size_lo or size > f.size_hi)) return false;
        if (f.has_time and (mtime < f.t_lo or mtime >= f.t_hi)) return false;
        return true;
    }
};

fn bit(k: filetype.Kind) u16 {
    return @as(u16, 1) << @intCast(@backingInt(k));
}

fn extOf(name: []align(1) const u16) []align(1) const u16 {
    var i = name.len;
    while (i > 0) : (i -= 1) {
        if (name[i - 1] == '.') return if (i - 1 == 0) name[0..0] else name[i..];
        if (name[i - 1] == '\\') break;
    }
    return name[0..0];
}

/// `b` 已经是大写
fn eqlFold(a: []align(1) const u16, b: []const u16) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| {
        const u = if (x >= 'a' and x <= 'z') x - 32 else x;
        if (u != y) return false;
    }
    return true;
}

fn eql(a: []const u16, comptime b: []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| if (x != y) return false;
    return true;
}

fn eqlW(a: []const u16, b: []const u16) bool {
    return std.mem.eql(u16, a, b);
}

pub const Key = enum { size, date, ext, kind, content };

fn keyOf(k: []const u16) ?Key {
    if (eql(k, "SIZE") or eqlW(k, L("大小"))) return .size;
    if (eql(k, "DATEMODIFIED") or eql(k, "MODIFIED") or eql(k, "DATE") or eqlW(k, L("修改日期")) or eqlW(k, L("日期"))) return .date;
    if (eql(k, "EXT") or eql(k, "FILEEXT") or eqlW(k, L("扩展名"))) return .ext;
    if (eql(k, "KIND") or eql(k, "TYPE") or eqlW(k, L("类型")) or eqlW(k, L("种类"))) return .kind;
    if (eql(k, "CONTENT") or eqlW(k, L("内容"))) return .content;
    return null;
}

/// 词是不是 `content:` / `内容:`（search.Matcher 要从原文里取值，保留大小写）。
pub fn isContentKey(tok: []const u16) bool {
    const colon = std.mem.indexOfAny(u16, tok, &[_]u16{ ':', 0xFF1A }) orelse return false;
    return keyOf(tok[0..colon]) == .content;
}

/// `tok` 是一个已经折叠成大写、去掉了引号的词。是筛选就记进 `f` 并返回 true。
pub fn parse(f: *Filter, tok: []const u16, clock: Clock) bool {
    const colon = std.mem.indexOfAny(u16, tok, &[_]u16{ ':', 0xFF1A }) orelse return false;
    const key = keyOf(tok[0..colon]) orelse return false;
    const v = tok[colon + 1 ..];
    if (v.len == 0) return false;
    return switch (key) {
        .size => parseSize(f, v),
        .date => parseDate(f, v, clock),
        .ext => parseExt(f, v),
        .kind => parseKind(f, v),
        .content => blk: {
            f.content = v; // 先指向折叠过的值，Matcher 再换成原文
            break :blk true;
        },
    };
}

// ---------------------------------------------------------------- 比较运算

const Op = enum { gt, ge, lt, le, eq };

fn splitOp(v: []const u16) struct { Op, []const u16 } {
    if (v.len >= 2 and v[0] == '>' and v[1] == '=') return .{ .ge, v[2..] };
    if (v.len >= 2 and v[0] == '<' and v[1] == '=') return .{ .le, v[2..] };
    if (v.len >= 1 and v[0] == '>') return .{ .gt, v[1..] };
    if (v.len >= 1 and v[0] == '<') return .{ .lt, v[1..] };
    if (v.len >= 1 and v[0] == '=') return .{ .eq, v[1..] };
    return .{ .eq, v };
}

fn rangeSplit(v: []const u16) ?struct { []const u16, []const u16 } {
    const i = std.mem.indexOf(u16, v, &[_]u16{ '.', '.' }) orelse return null;
    return .{ v[0..i], v[i + 2 ..] };
}

// ---------------------------------------------------------------- 大小

/// 一个大小值：[lo, hi)，hi 是“这一格”的上界（只写 10MB 时用）。
const SizeVal = struct { lo: u64, cell: u64 };

fn sizeVal(s: []const u16) ?SizeVal {
    var i: usize = 0;
    var int: u64 = 0;
    var digits: usize = 0;
    while (i < s.len and s[i] >= '0' and s[i] <= '9') : (i += 1) {
        int = std.math.mul(u64, int, 10) catch return null;
        int = std.math.add(u64, int, s[i] - '0') catch return null;
        digits += 1;
    }
    var frac: u64 = 0;
    var frac_div: u64 = 1;
    if (i < s.len and s[i] == '.') {
        i += 1;
        while (i < s.len and s[i] >= '0' and s[i] <= '9' and frac_div < 1_000_000) : (i += 1) {
            frac = frac * 10 + (s[i] - '0');
            frac_div *= 10;
            digits += 1;
        }
    }
    if (digits == 0) return null;
    const unit_s = s[i..];
    const unit: u64 = if (unit_s.len == 0 or eql(unit_s, "B"))
        1
    else if (eql(unit_s, "K") or eql(unit_s, "KB"))
        1 << 10
    else if (eql(unit_s, "M") or eql(unit_s, "MB"))
        1 << 20
    else if (eql(unit_s, "G") or eql(unit_s, "GB"))
        1 << 30
    else if (eql(unit_s, "T") or eql(unit_s, "TB"))
        1 << 40
    else
        return null;
    const whole = std.math.mul(u64, int, unit) catch return null;
    const part = frac * unit / frac_div;
    return .{ .lo = whole +| part, .cell = unit };
}

fn parseSize(f: *Filter, v: []const u16) bool {
    if (eql(v, "EMPTY") or eqlW(v, L("空"))) return setSize(f, 0, 0);
    if (rangeSplit(v)) |r| {
        const a = sizeVal(r[0]) orelse return false;
        const b = sizeVal(r[1]) orelse return false;
        return setSize(f, a.lo, b.lo);
    }
    const op, const rest = splitOp(v);
    const x = sizeVal(rest) orelse return false;
    return switch (op) {
        .gt => setSize(f, x.lo +| 1, std.math.maxInt(u64)),
        .ge => setSize(f, x.lo, std.math.maxInt(u64)),
        .lt => if (x.lo == 0) setSize(f, 1, 0) else setSize(f, 0, x.lo - 1),
        .le => setSize(f, 0, x.lo),
        .eq => setSize(f, x.lo, x.lo +| (x.cell - 1)),
    };
}

/// 多个大小条件取交集
fn setSize(f: *Filter, lo: u64, hi: u64) bool {
    f.has_size = true;
    f.size_lo = @max(f.size_lo, lo);
    f.size_hi = @min(f.size_hi, hi);
    return true;
}

// ---------------------------------------------------------------- 日期

/// 本地日历上的一段 [lo, hi)，单位：从 1601-01-01 起的天数
const DayRange = struct { lo: i64, hi: i64 };

/// Howard Hinnant 的 days_from_civil：公历日期 → 1970-01-01 起的天数
fn daysFromCivil(y0: i64, m: i64, d: i64) i64 {
    const y = if (m <= 2) y0 - 1 else y0;
    const era = @divFloor(y, 400);
    const yoe = y - era * 400;
    const mp = @mod(m + 9, 12);
    const doy = @divFloor(153 * mp + 2, 5) + d - 1;
    const doe = yoe * 365 + @divFloor(yoe, 4) - @divFloor(yoe, 100) + doy;
    return era * 146097 + doe - 719468;
}

fn day1601(y: i64, m: i64, d: i64) i64 {
    return daysFromCivil(y, m, d) + days_1601_to_1970;
}

const Civil = struct { y: i64, m: i64, d: i64 };

fn civilFromDay1601(day: i64) Civil {
    const z = day - days_1601_to_1970 + 719468;
    const era = @divFloor(z, 146097);
    const doe = z - era * 146097;
    const yoe = @divFloor(doe - @divFloor(doe, 1460) + @divFloor(doe, 36524) - @divFloor(doe, 146096), 365);
    const doy = doe - (365 * yoe + @divFloor(yoe, 4) - @divFloor(yoe, 100));
    const mp = @divFloor(5 * doy + 2, 153);
    const d = doy - @divFloor(153 * mp + 2, 5) + 1;
    const m = if (mp < 10) mp + 3 else mp - 9;
    return .{ .y = yoe + era * 400 + @as(i64, if (m <= 2) 1 else 0), .m = m, .d = d };
}

fn monthRange(y: i64, m: i64) DayRange {
    const ny = if (m == 12) y + 1 else y;
    const nm = if (m == 12) 1 else m + 1;
    return .{ .lo = day1601(y, m, 1), .hi = day1601(ny, nm, 1) };
}

fn keyword(v: []const u16, today: i64) ?DayRange {
    // 去掉空格（"THIS WEEK" 和 "THISWEEK" 一样）
    var buf: [24]u16 = undefined;
    var n: usize = 0;
    for (v) |c| {
        if (c == ' ') continue;
        if (n == buf.len) return null;
        buf[n] = c;
        n += 1;
    }
    const k = buf[0..n];
    // 1601-01-01 是星期一，所以 today mod 7 = 0 就是星期一
    const week_start = today - @mod(today, 7);
    const c = civilFromDay1601(today);
    if (eql(k, "TODAY") or eqlW(k, L("今天"))) return .{ .lo = today, .hi = today + 1 };
    if (eql(k, "YESTERDAY") or eqlW(k, L("昨天"))) return .{ .lo = today - 1, .hi = today };
    if (eql(k, "THISWEEK") or eqlW(k, L("本周"))) return .{ .lo = week_start, .hi = week_start + 7 };
    if (eql(k, "LASTWEEK") or eqlW(k, L("上周"))) return .{ .lo = week_start - 7, .hi = week_start };
    if (eql(k, "THISMONTH") or eqlW(k, L("本月"))) return monthRange(c.y, c.m);
    if (eql(k, "LASTMONTH") or eqlW(k, L("上月")) or eqlW(k, L("上个月"))) return if (c.m == 1) monthRange(c.y - 1, 12) else monthRange(c.y, c.m - 1);
    if (eql(k, "THISYEAR") or eqlW(k, L("今年"))) return .{ .lo = day1601(c.y, 1, 1), .hi = day1601(c.y + 1, 1, 1) };
    if (eql(k, "LASTYEAR") or eqlW(k, L("去年"))) return .{ .lo = day1601(c.y - 1, 1, 1), .hi = day1601(c.y, 1, 1) };
    return null;
}

/// 2026 / 2026-03 / 2026-03-15（分隔符 - / . 都行）
fn dateVal(v: []const u16, today: i64) ?DayRange {
    if (keyword(v, today)) |r| return r;
    var parts: [3]i64 = undefined;
    var np: usize = 0;
    var i: usize = 0;
    while (i <= v.len) {
        var x: i64 = 0;
        var digits: usize = 0;
        while (i < v.len and v[i] >= '0' and v[i] <= '9' and digits < 5) : (i += 1) {
            x = x * 10 + (v[i] - '0');
            digits += 1;
        }
        if (digits == 0 or np == 3) return null;
        parts[np] = x;
        np += 1;
        if (i == v.len) break;
        if (v[i] != '-' and v[i] != '/' and v[i] != '.') return null;
        i += 1;
    }
    const y = parts[0];
    if (y < 1601 or y > 30827) return null;
    switch (np) {
        1 => return .{ .lo = day1601(y, 1, 1), .hi = day1601(y + 1, 1, 1) },
        2 => {
            if (parts[1] < 1 or parts[1] > 12) return null;
            return monthRange(y, parts[1]);
        },
        3 => {
            const m = parts[1];
            const d = parts[2];
            if (m < 1 or m > 12 or d < 1 or d > 31) return null;
            const r = monthRange(y, m);
            const lo = day1601(y, m, d);
            if (lo >= r.hi) return null; // 2 月 30 日之类
            return .{ .lo = lo, .hi = lo + 1 };
        },
        else => return null,
    }
}

fn parseDate(f: *Filter, v: []const u16, clock: Clock) bool {
    const today = @divFloor(clock.now + clock.bias, ticks_per_day);
    var lo_day: ?i64 = null;
    var hi_day: ?i64 = null;
    if (rangeSplit(v)) |r| {
        const a = dateVal(r[0], today) orelse return false;
        const b = dateVal(r[1], today) orelse return false;
        lo_day = a.lo;
        hi_day = b.hi;
    } else {
        const op, const rest = splitOp(v);
        const x = dateVal(rest, today) orelse return false;
        switch (op) {
            .gt => lo_day = x.hi,
            .ge => lo_day = x.lo,
            .lt => hi_day = x.lo,
            .le => hi_day = x.hi,
            .eq => {
                lo_day = x.lo;
                hi_day = x.hi;
            },
        }
    }
    f.has_time = true;
    // 本地日界 → UTC 的 FILETIME
    if (lo_day) |d| f.t_lo = @max(f.t_lo, d * ticks_per_day - clock.bias);
    if (hi_day) |d| f.t_hi = @min(f.t_hi, d * ticks_per_day - clock.bias);
    return true;
}

// ---------------------------------------------------------------- 扩展名、类型

fn parseExt(f: *Filter, v: []const u16) bool {
    var it = std.mem.tokenizeAny(u16, v, &[_]u16{ ';', ',', 0xFF1B, 0xFF0C });
    var any = false;
    while (it.next()) |e0| {
        const e = if (e0[0] == '.') e0[1..] else e0;
        if (e.len == 0 or f.n_ext == max_exts) continue;
        f.exts[f.n_ext] = e;
        f.n_ext += 1;
        any = true;
    }
    return any;
}

fn parseKind(f: *Filter, v: []const u16) bool {
    if (eql(v, "FOLDER") or eql(v, "FOLDERS") or eqlW(v, L("文件夹"))) {
        f.dir = true;
        return true;
    }
    if (eql(v, "FILE") or eql(v, "FILES") or eqlW(v, L("文件"))) {
        f.dir = false;
        return true;
    }
    const k: u16 = if (eql(v, "PICTURE") or eql(v, "PICTURES") or eql(v, "IMAGE") or eql(v, "PIC") or eqlW(v, L("图片")) or eqlW(v, L("图像")))
        bit(.image)
    else if (eql(v, "VIDEO") or eql(v, "VIDEOS") or eql(v, "MOVIE") or eqlW(v, L("视频")))
        bit(.video)
    else if (eql(v, "MUSIC") or eql(v, "AUDIO") or eql(v, "SONG") or eqlW(v, L("音乐")) or eqlW(v, L("音频")))
        bit(.audio)
    else if (eql(v, "DOCUMENT") or eql(v, "DOCUMENTS") or eql(v, "DOC") or eqlW(v, L("文档")))
        bit(.document) | bit(.text)
    else if (eql(v, "TEXT") or eqlW(v, L("文本")))
        bit(.text)
    else if (eql(v, "ARCHIVE") or eql(v, "COMPRESSED") or eql(v, "ZIP") or eqlW(v, L("压缩包")) or eqlW(v, L("压缩文件")))
        bit(.archive)
    else if (eql(v, "PROGRAM") or eql(v, "PROGRAMS") or eql(v, "APP") or eql(v, "EXE") or eqlW(v, L("程序")) or eqlW(v, L("应用")))
        bit(.executable)
    else if (eql(v, "CODE") or eql(v, "SOURCE") or eqlW(v, L("代码")))
        bit(.code)
    else
        return false;
    f.kinds |= k;
    return true;
}

// ---------------------------------------------------------------- tests

const t = std.testing;

fn upper(comptime s: []const u8) []const u16 {
    const w = comptime L(s);
    const out = comptime blk: {
        var b: [w.len]u16 = undefined;
        for (w, 0..) |c, i| b[i] = if (c >= 'a' and c <= 'z') c - 32 else c;
        break :blk b;
    };
    return &out;
}

test "大小" {
    var f: Filter = .{};
    try t.expect(parse(&f, upper("size:>10mb"), .{}));
    try t.expect(!f.okMeta(false, 10 << 20, 0));
    try t.expect(f.okMeta(false, (10 << 20) + 1, 0));
    try t.expect(!f.okMeta(true, 1 << 40, 0)); // 文件夹没有大小
    f = .{};
    try t.expect(parse(&f, upper("size:1.5k..2k"), .{}));
    try t.expect(f.okMeta(false, 1536, 0) and f.okMeta(false, 2048, 0) and !f.okMeta(false, 1535, 0) and !f.okMeta(false, 2049, 0));
    f = .{};
    try t.expect(parse(&f, upper("大小:10MB"), .{}));
    try t.expect(f.okMeta(false, 10 << 20, 0) and f.okMeta(false, (11 << 20) - 1, 0) and !f.okMeta(false, 11 << 20, 0));
    f = .{};
    try t.expect(parse(&f, upper("size:empty"), .{}));
    try t.expect(f.okMeta(false, 0, 0) and !f.okMeta(false, 1, 0));
    f = .{};
    try t.expect(!parse(&f, upper("size:big"), .{}));
    try t.expect(!parse(&f, upper("size:"), .{}));
    try t.expect(!parse(&f, upper("sizes:>1"), .{}));
}

test "日期" {
    // 现在 = 2026-12-02（星期三）10:00 UTC，本地 = UTC+8
    const h: i64 = 36_000_000_000;
    const now = day1601(2026, 12, 2) * ticks_per_day + 10 * h;
    const clock: Clock = .{ .now = now, .bias = 8 * h };
    const at = struct {
        fn f(y: i64, m: i64, d: i64, hour: i64) i64 {
            // 本地时间 → UTC
            return day1601(y, m, d) * ticks_per_day + hour * 36_000_000_000 - 8 * 36_000_000_000;
        }
    }.f;
    var f: Filter = .{};
    try t.expect(parse(&f, upper("datemodified:today"), clock));
    try t.expect(f.okMeta(false, 0, at(2026, 12, 2, 0)) and f.okMeta(false, 0, at(2026, 12, 2, 23)));
    try t.expect(!f.okMeta(false, 0, at(2026, 12, 1, 23)) and !f.okMeta(false, 0, at(2026, 12, 3, 0)));
    f = .{};
    try t.expect(parse(&f, upper("修改日期:本周"), clock)); // 11-30（一）到 12-06（日）
    try t.expect(f.okMeta(false, 0, at(2026, 11, 30, 0)) and f.okMeta(false, 0, at(2026, 12, 6, 23)));
    try t.expect(!f.okMeta(false, 0, at(2026, 11, 29, 23)) and !f.okMeta(false, 0, at(2026, 12, 7, 0)));
    f = .{};
    try t.expect(parse(&f, upper("modified:lastmonth"), clock));
    try t.expect(f.okMeta(false, 0, at(2026, 11, 1, 0)) and f.okMeta(false, 0, at(2026, 11, 30, 23)) and !f.okMeta(false, 0, at(2026, 12, 1, 0)));
    f = .{};
    try t.expect(parse(&f, upper("date:>2026-03-15"), clock));
    try t.expect(!f.okMeta(false, 0, at(2026, 3, 15, 23)) and f.okMeta(false, 0, at(2026, 3, 16, 0)));
    f = .{};
    try t.expect(parse(&f, upper("date:2025..2026/2"), clock));
    try t.expect(f.okMeta(false, 0, at(2025, 1, 1, 0)) and f.okMeta(false, 0, at(2026, 2, 28, 23)) and !f.okMeta(false, 0, at(2026, 3, 1, 0)) and !f.okMeta(false, 0, at(2024, 12, 31, 23)));
    f = .{};
    try t.expect(!parse(&f, upper("date:2026-02-30"), clock));
    try t.expect(!parse(&f, upper("date:soon"), clock));
    // 往返
    for ([_]i64{ day1601(1601, 1, 1), day1601(2000, 2, 29), day1601(2026, 12, 31) }) |d| {
        const c = civilFromDay1601(d);
        try t.expectEqual(d, day1601(c.y, c.m, c.d));
    }
    try t.expectEqual(@as(i64, 0), day1601(1601, 1, 1));
}

test "扩展名、类型" {
    var f: Filter = .{};
    try t.expect(parse(&f, upper("ext:.jpg;png"), .{}));
    try t.expect(f.okName(L("a.JPG"), false) and f.okName(L("b.png"), false) and !f.okName(L("c.gif"), false) and !f.okName(L("jpg"), false));
    try t.expect(!f.okName(L("x.jpg"), true));
    f = .{};
    try t.expect(parse(&f, upper("kind:folder"), .{}));
    try t.expect(f.okName(L("src"), true) and !f.okName(L("a.txt"), false));
    f = .{};
    try t.expect(parse(&f, upper("类型:图片"), .{}));
    try t.expect(f.okName(L("a.jpeg"), false) and !f.okName(L("a.mp4"), false));
    try t.expect(!parse(&f, upper("kind:spaceship"), .{}));
}
