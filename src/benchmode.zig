//! zfe.exe 的基准模式，命令行和输出格式与 Arke 的 `--bench list|startup` 一致，
//! 这样同一个 CI 脚本可以在同一台机器上、对同一个文件夹交替运行两个程序，直接比较中位数。
//!
//!   zfe.exe <文件夹> --bench list    --bench-out <文件>   无窗口：枚举 + 排序，报告用时和峰值内存
//!   zfe.exe <文件夹> --bench startup --bench-out <文件>   打开窗口：第一帧、第一次完整列出文件夹，然后退出
//!
//! 输出是 `key: value` 行（追加到 --bench-out）：
//!   list：items、list_enumerate_ms、list_sort_ms、list_total_ms、peak_working_set_bytes
//!   startup：entries、first_frame_ms、first_listing_ms、list_enumerate_ms、list_sort_ms、
//!            list_total_ms、first_frame_unix_ms、first_listing_unix_ms
//! *_ms 从 main() 开始算（Arke 从它的 app_main 开始算）；*_unix_ms 是墙上时间，
//! CI 脚本用它减去进程创建时间，得到两边口径完全相同的“从启动进程开始”的数字。

const std = @import("std");
const core = @import("core");
const win32 = @import("platform/win/win32.zig");
const dirscan = @import("platform/win/dirscan.zig");
const ntdll = std.os.windows.ntdll;

pub const Mode = enum { list, startup };

pub const Args = struct {
    mode: Mode,
    out: ?[]const u8,
};

/// 从命令行里找 `--bench <mode>` 和 `--bench-out <file>`。
pub fn parse(args: []const [:0]const u8) ?Args {
    var mode: ?Mode = null;
    var out: ?[]const u8 = null;
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--bench") and i + 1 < args.len) {
            i += 1;
            mode = std.meta.stringToEnum(Mode, args[i]);
        } else if (std.mem.eql(u8, args[i], "--bench-out") and i + 1 < args.len) {
            i += 1;
            out = args[i];
        }
    }
    return .{ .mode = mode orelse return null, .out = out };
}

/// main() 开头记下的时刻。
pub var t0_qpc: i64 = 0;
pub var t0_unix_ms: f64 = 0;

pub fn markStart() void {
    t0_qpc = qpc();
    t0_unix_ms = unixMs();
}

pub fn qpc() i64 {
    var v: i64 = 0;
    _ = ntdll.RtlQueryPerformanceCounter(&v);
    return v;
}

pub fn msBetween(a: i64, b: i64) f64 {
    var freq: i64 = 1;
    _ = ntdll.RtlQueryPerformanceFrequency(&freq);
    return @as(f64, @floatFromInt(b - a)) * 1000.0 / @as(f64, @floatFromInt(freq));
}

/// 自 main() 开始的毫秒数 → 墙上时间（Unix 毫秒）。
pub fn unixAt(ms_since_start: f64) f64 {
    return t0_unix_ms + ms_since_start;
}

fn unixMs() f64 {
    var ft: std.os.windows.FILETIME = undefined;
    win32.GetSystemTimePreciseAsFileTime(&ft);
    const ticks: u64 = (@as(u64, ft.dwHighDateTime) << 32) | ft.dwLowDateTime;
    // FILETIME 从 1601 年起，单位 100 ns
    return @as(f64, @floatFromInt(ticks - 116444736000000000)) / 10_000.0;
}

pub fn peakWorkingSet() ?u64 {
    var c: win32.PROCESS_MEMORY_COUNTERS = .{};
    if (!win32.K32GetProcessMemoryInfo(win32.GetCurrentProcess(), &c, @sizeOf(win32.PROCESS_MEMORY_COUNTERS)).toBool()) return null;
    return c.PeakWorkingSetSize;
}

/// 把报告追加到 --bench-out（GUI 程序没有控制台，所以只写文件）。
pub fn writeReport(io: std.Io, out: ?[]const u8, text: []const u8) void {
    const path = out orelse return;
    const f = std.Io.Dir.cwd().createFile(io, path, .{ .truncate = false }) catch return;
    defer f.close(io);
    const len = f.length(io) catch 0;
    f.writePositionalAll(io, text, len) catch {};
}

/// `--bench list`：和界面加载文件夹用的是同一套代码（dirscan.scan + List.sort，按名称升序、文件夹在前）。
pub fn runList(io: std.Io, gpa: std.mem.Allocator, folder: []const u16, out: ?[]const u8) !void {
    var nt_buf: [core.path.max_len + 8]u16 = undefined;
    const nt = try core.path.toNt(&nt_buf, folder);
    const buf = try gpa.alignedAlloc(u8, .@"8", dirscan.buffer_size);
    defer gpa.free(buf);
    var never: std.atomic.Value(u32) = .init(0);

    var list: core.entries.List = .{};
    defer list.deinit(gpa);
    const t0 = qpc();
    try dirscan.scan(gpa, nt, &list, buf[0..dirscan.buffer_size], .{ .current = &never, .mine = 0 });
    const t1 = qpc();
    try list.sort(gpa, .name, .asc);
    const t2 = qpc();

    var text_buf: [512]u8 = undefined;
    const text = std.fmt.bufPrint(&text_buf,
        \\== zfe bench list
        \\items: {d}
        \\list_enumerate_ms: {d:.1}
        \\list_sort_ms: {d:.1}
        \\list_total_ms: {d:.1}
        \\peak_working_set_bytes: {d}
        \\
        \\
    , .{
        list.len(),
        msBetween(t0, t1),
        msBetween(t1, t2),
        msBetween(t0, t2),
        if (peakWorkingSet()) |b| @as(i64, @intCast(b)) else -1,
    }) catch return;
    writeReport(io, out, text);
}

/// `--bench startup` 的状态，由界面在第一帧和第一次完整列出后填写。
pub const Startup = struct {
    io: std.Io,
    out: ?[]const u8,
    first_frame_ms: ?f64 = null,
    done: bool = false,

    pub fn report(s: *Startup, entries: usize, enumerate_ms: f64, sort_ms: f64) void {
        const listing_ms = msBetween(t0_qpc, qpc());
        const frame_ms = s.first_frame_ms orelse listing_ms;
        var text_buf: [768]u8 = undefined;
        const text = std.fmt.bufPrint(&text_buf,
            \\== zfe bench startup
            \\entries: {d}
            \\first_frame_ms: {d:.1}
            \\first_listing_ms: {d:.1}
            \\list_enumerate_ms: {d:.1}
            \\list_sort_ms: {d:.1}
            \\list_total_ms: {d:.1}
            \\first_frame_unix_ms: {d:.1}
            \\first_listing_unix_ms: {d:.1}
            \\
            \\
        , .{
            entries,
            frame_ms,
            listing_ms,
            enumerate_ms,
            sort_ms,
            enumerate_ms + sort_ms,
            unixAt(frame_ms),
            unixAt(listing_ms),
        }) catch return;
        writeReport(s.io, s.out, text);
        s.done = true;
    }
};
