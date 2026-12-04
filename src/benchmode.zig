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
//!
//! 另外三种也照着 Arke 的同名模式做（Arke 源码 crates/app/src/bench.rs、bench_index.rs）：
//!   zfe.exe <文件夹> --bench scroll       打开窗口，列出后每帧往下滚 40 行直到底部
//!   zfe.exe <文件夹> --bench scroll-grid  同上，但切到大图标、每帧滚 2 排（边滚边出缩略图）
//!   zfe.exe --bench index                 无窗口：给每个本地 NTFS 卷从头建整卷文件名索引
//! scroll 的报告和 Arke 一样有 loading_frames / scroll_frames（帧间隔，n avg p50 p95 p99 max）、
//! scroll_frames_over_33ms；另有每帧 CPU 时间（开始画到提交给 Direct2D 之前，对应 Arke 的
//! ARKE_FRAME_LOG 里“从 render 开始到 paint 结束”），以及便于脚本读的单值键。
//! index 的报告先按 Arke 的格式写人读的几行（items、time、memory、private），再写单值键。

const std = @import("std");
const core = @import("core");
const win32 = @import("platform/win/win32.zig");
const dirscan = @import("platform/win/dirscan.zig");
const mft = @import("platform/win/mft.zig");
const ntdll = std.os.windows.ntdll;

pub const Mode = enum {
    list,
    startup,
    scroll,
    @"scroll-grid",
    index,

    /// 打开窗口的模式
    pub fn windowed(m: Mode) bool {
        return m == .startup or m == .scroll or m == .@"scroll-grid";
    }
};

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

/// scroll / scroll-grid 滚动时打开：界面把每帧花在文字、图标上的时间累加到这里，onFrame 取走清零。
pub var profile: bool = false;
pub var text_ticks: i64 = 0;
pub var icon_ticks: i64 = 0;
/// 整个文件列表（paintRows，含文字、图标、背景）和 EndDraw（Direct2D 提交、光栅化、Present）
pub var rows_ticks: i64 = 0;
pub var present_ticks: i64 = 0;
/// 详细信息视图各列的文字内容（日期换算、类型名、大小格式化）
pub var cell_ticks: i64 = 0;
/// 这一帧文字排版缓存没命中、新排版的条数
pub var text_misses: u32 = 0;
pub var t0_unix_ms: f64 = 0;

pub fn markStart() void {
    t0_qpc = qpc();
    t0_unix_ms = unixMs();
}

extern "kernel32" fn GetProcessTimes(std.os.windows.HANDLE, *std.os.windows.FILETIME, *std.os.windows.FILETIME, *std.os.windows.FILETIME, *std.os.windows.FILETIME) callconv(.winapi) win32.BOOL;

/// 冷启动各阶段（startup 模式才记）：从 main() 开始的毫秒数。
pub var recording: bool = false;
const max_phases = 24;
var phase_names: [max_phases][]const u8 = undefined;
var phase_at: [max_phases]f64 = undefined;
var n_phases: usize = 0;

pub fn phase(name: []const u8) void {
    if (!recording or n_phases >= max_phases) return;
    phase_names[n_phases] = name;
    phase_at[n_phases] = msBetween(t0_qpc, qpc());
    n_phases += 1;
}

/// 第一帧之前窗口过程处理每种消息花的时间（含嵌套在里面的消息和 DefWindowProc），按消息号和嵌套深度合计。
/// 只在 startup 模式、第一帧提交之前记，用来找 ShowWindow 那一段的时间花在哪。
pub var msg_depth: u8 = 0;
pub var msgs_done: bool = false;
const MsgStat = struct { msg: u32, depth: u8, ms: f64, n: u32 };
var msg_stats: [64]MsgStat = undefined;
var n_msg: usize = 0;

pub fn msgTime(msg: u32, depth: u8, ms: f64) void {
    for (msg_stats[0..n_msg]) |*m| if (m.msg == msg and m.depth == depth) {
        m.ms += ms;
        m.n += 1;
        return;
    };
    if (n_msg == msg_stats.len) return;
    msg_stats[n_msg] = .{ .msg = msg, .depth = depth, .ms = ms, .n = 1 };
    n_msg += 1;
}

/// 进程创建（内核记的时刻）到 main() 开头：加载器映射 exe 和导入的 DLL、运行库初始化。
fn processToMainMs() ?f64 {
    var c: std.os.windows.FILETIME = undefined;
    var e: std.os.windows.FILETIME = undefined;
    var k: std.os.windows.FILETIME = undefined;
    var u: std.os.windows.FILETIME = undefined;
    if (!GetProcessTimes(win32.GetCurrentProcess(), &c, &e, &k, &u).toBool()) return null;
    const ticks: u64 = (@as(u64, c.dwHighDateTime) << 32) | c.dwLowDateTime;
    const created = @as(f64, @floatFromInt(ticks - 116444736000000000)) / 10_000.0;
    return t0_unix_ms - created;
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
    const c = memoryCounters() orelse return null;
    return c.PeakWorkingSetSize;
}

fn memoryCounters() ?win32.PROCESS_MEMORY_COUNTERS {
    var c: win32.PROCESS_MEMORY_COUNTERS = .{};
    if (!win32.K32GetProcessMemoryInfo(win32.GetCurrentProcess(), &c, @sizeOf(win32.PROCESS_MEMORY_COUNTERS)).toBool()) return null;
    return c;
}

/// 本地固定盘、NTFS（和 mft.zig 建索引时的条件一样）。
fn localNtfs(letter: u16) bool {
    var root = [_:0]u16{ letter, ':', '\\' };
    if (win32.GetDriveTypeW(&root) != win32.DRIVE_FIXED) return false;
    var fs: [16]u16 = undefined;
    if (!win32.GetVolumeInformationW(&root, null, 0, null, null, null, &fs, fs.len).toBool()) return false;
    const n = std.mem.indexOfScalar(u16, &fs, 0) orelse return false;
    return std.mem.eql(u16, fs[0..n], &[_]u16{ 'N', 'T', 'F', 'S' });
}

/// `--bench index`：和后台建索引同一套代码（mft.buildMapped：读 MFT、存成文件、映射回来），每个本地 NTFS 卷从头建一遍。
/// 索引留着再量“建完以后”的内存（和 Arke 一样：建完的索引就是要常驻的那份）。
/// 文件放在 %TEMP%，量完删掉（Arke 的基准也是建在临时文件夹里）。
pub fn runIndex(io: std.Io, gpa: std.mem.Allocator, out: ?[]const u8) !void {
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(gpa);
    const w = struct {
        fn print(t: *std.ArrayList(u8), a: std.mem.Allocator, comptime f: []const u8, args: anytype) void {
            t.print(a, f, args) catch {};
        }
    }.print;
    w(&text, gpa, "== zfe bench index\n", .{});
    var built: [26]?mft.Built = @splat(null);
    var paths: [26][300]u16 = undefined;
    var has_path: [26]bool = @splat(false);
    defer for (&built, 0..) |*mb, k| if (mb.*) |*b| {
        b.ix.deinit(gpa);
        if (b.mapped) |m| m.close();
        if (has_path[k]) _ = win32.DeleteFileW(@ptrCast(&paths[k]));
    };
    var items: usize = 0;
    var volumes: usize = 0;
    var file_bytes: usize = 0;
    var tmp: [261]u16 = undefined;
    const tmp_len = win32.GetTempPathW(tmp.len, &tmp);
    const t0 = qpc();
    const mask = win32.GetLogicalDrives();
    for (0..26) |k| {
        if (mask & (@as(u32, 1) << @intCast(k)) == 0) continue;
        const letter: u16 = @intCast('A' + k);
        if (!localNtfs(letter)) continue;
        const vol = switch (mft.openVolume(letter)) {
            .ok => |h| h,
            .err => |e| {
                w(&text, gpa, "  {c}:\\  打不开卷（Win32 错误 {d}，要管理员权限）\n", .{ @as(u8, @intCast(letter)), e });
                continue;
            },
        };
        defer std.os.windows.CloseHandle(vol);
        var hdr: core.index.Index.Header = .{ .next_usn = std.math.maxInt(i64) };
        switch (mft.queryJournal(vol)) {
            .ok => |j| {
                hdr.journal_id = j.id;
                hdr.next_usn = j.next_usn;
            },
            .err => {},
        }
        if (tmp_len > 0 and tmp_len + 32 < paths[k].len) {
            const name = std.unicode.utf8ToUtf16LeStringLiteral("zfe-bench-index-");
            @memcpy(paths[k][0..tmp_len], tmp[0..tmp_len]);
            @memcpy(paths[k][tmp_len..][0..name.len], name);
            paths[k][tmp_len + name.len] = letter;
            const ext = std.unicode.utf8ToUtf16LeStringLiteral(".bin");
            @memcpy(paths[k][tmp_len + name.len + 1 ..][0..ext.len], ext);
            paths[k][tmp_len + name.len + 1 + ext.len] = 0;
            has_path[k] = true;
        }
        const v0 = qpc();
        built[k] = try mft.buildMapped(gpa, vol, hdr.next_usn, if (has_path[k]) @ptrCast(&paths[k]) else null, hdr);
        const b = &built[k].?;
        w(&text, gpa, "  {c}:\\  NTFS master file table，{d} 项（{d} 个不同的名字），{d:.1} s，{s} {d:.1} MB\n", .{
            @as(u8, @intCast(letter)),
            b.ix.len(),
            b.ix.name_off.len(),
            msBetween(v0, qpc()) / 1000,
            if (b.mapped != null) "映射的索引文件" else "没存成文件，堆上",
            @as(f64, @floatFromInt(if (b.mapped != null) b.file_bytes else heapBytes(&b.ix))) / (1024.0 * 1024.0),
        });
        items += b.ix.len();
        file_bytes += b.file_bytes;
        volumes += 1;
    }
    const total_ms = msBetween(t0, qpc());
    const c = memoryCounters() orelse win32.PROCESS_MEMORY_COUNTERS{};
    const mb = 1024.0 * 1024.0;
    w(&text, gpa, "  items      {d}\n  time       {d:.1} s\n", .{ items, total_ms / 1000 });
    w(&text, gpa, "  memory     peak {d:.0} MB, after {d:.0} MB (working set)\n", .{ @as(f64, @floatFromInt(c.PeakWorkingSetSize)) / mb, @as(f64, @floatFromInt(c.WorkingSetSize)) / mb });
    w(&text, gpa, "  private    peak {d:.0} MB, after {d:.0} MB\n", .{ @as(f64, @floatFromInt(c.PeakPagefileUsage)) / mb, @as(f64, @floatFromInt(c.PagefileUsage)) / mb });

    // 映射的页要到第一次搜索时才进工作集：搜一次全部卷（每个名字和每一条都会碰到），再量一次，如实报告
    var hits: usize = 0;
    const s0 = qpc();
    if (core.search.Matcher.init(gpa, std.unicode.utf8ToUtf16LeStringLiteral("*.dll")) catch null) |m0| {
        var m = m0;
        defer m.deinit(gpa);
        for (&built) |*mb2| if (mb2.*) |*b| {
            const found = core.index.searchParallel(&b.ix, gpa, &m, core.index.root_record, std.math.maxInt(usize), 0) catch continue;
            hits += found.len;
            gpa.free(found);
        };
    }
    const search_ms = msBetween(s0, qpc());
    const c2 = memoryCounters() orelse win32.PROCESS_MEMORY_COUNTERS{};
    w(&text, gpa, "  first search *.dll: {d} hits, {d:.1} ms; then working set {d:.0} MB, private {d:.0} MB\n", .{
        hits, search_ms, @as(f64, @floatFromInt(c2.WorkingSetSize)) / mb, @as(f64, @floatFromInt(c2.PagefileUsage)) / mb,
    });
    w(&text, gpa, "volumes: {d}\nindex_items: {d}\nindex_ms: {d:.1}\npeak_working_set_bytes: {d}\nworking_set_bytes: {d}\npeak_private_bytes: {d}\nprivate_bytes: {d}\nindex_file_bytes: {d}\nsearch_ms: {d:.1}\nsearch_hits: {d}\nworking_set_after_search_bytes: {d}\nprivate_after_search_bytes: {d}\n\n", .{
        volumes,    items,     total_ms, c.PeakWorkingSetSize, c.WorkingSetSize, c.PeakPagefileUsage, c.PagefileUsage,
        file_bytes, search_ms, hits,     c2.WorkingSetSize,    c2.PagefileUsage,
    });
    writeReport(io, out, text.items);
}

fn heapBytes(ix: *const core.index.Index) usize {
    return (ix.parent.base.len + ix.meta.base.len + ix.name.base.len + ix.by_record.base.len + ix.name_off.base.len) * 4 + ix.pool.base.len;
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

/// 打开窗口的几种模式（startup / scroll / scroll-grid）的状态，界面每画完一帧调一次 onFrame。
pub const Startup = struct {
    io: std.Io,
    gpa: std.mem.Allocator,
    out: ?[]const u8,
    mode: Mode = .startup,
    first_frame_ms: ?f64 = null,
    /// 第一帧开始画（WM_PAINT 进来）的时刻：Arke 记“第一帧”就在这一步（GPUI 渲染前），对比时用这个
    first_frame_start_ms: ?f64 = null,
    done: bool = false,
    /// scroll：列表已经完整列出，正在滚
    scrolling: bool = false,
    last_frame: ?i64 = null,
    loading_frames: std.ArrayList(f64) = .empty,
    scroll_frames: std.ArrayList(f64) = .empty,
    scroll_cpu: std.ArrayList(f64) = .empty,
    scroll_text: std.ArrayList(f64) = .empty,
    scroll_icon: std.ArrayList(f64) = .empty,
    scroll_misses: std.ArrayList(f64) = .empty,
    scroll_rows: std.ArrayList(f64) = .empty,
    scroll_present: std.ArrayList(f64) = .empty,
    scroll_cells: std.ArrayList(f64) = .empty,

    /// 记一帧：frame_t0 是开始画的时刻，cpu_end 是画完、交给 Direct2D 提交之前。
    pub fn onFrame(s: *Startup, frame_t0: i64, cpu_end: i64) void {
        if (s.last_frame) |last| {
            const interval = msBetween(last, frame_t0);
            if (s.scrolling) {
                s.scroll_frames.append(s.gpa, interval) catch {};
                s.scroll_cpu.append(s.gpa, msBetween(frame_t0, cpu_end)) catch {};
                s.scroll_text.append(s.gpa, msBetween(0, text_ticks)) catch {};
                s.scroll_icon.append(s.gpa, msBetween(0, icon_ticks)) catch {};
                s.scroll_misses.append(s.gpa, @floatFromInt(text_misses)) catch {};
                s.scroll_rows.append(s.gpa, msBetween(0, rows_ticks)) catch {};
                s.scroll_present.append(s.gpa, msBetween(0, present_ticks)) catch {};
                text_ticks = 0;
                icon_ticks = 0;
                s.scroll_cells.append(s.gpa, msBetween(0, cell_ticks)) catch {};
                rows_ticks = 0;
                present_ticks = 0;
                cell_ticks = 0;
            } else s.loading_frames.append(s.gpa, interval) catch {};
        }
        s.last_frame = frame_t0;
    }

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
        var pt: std.ArrayList(u8) = .empty;
        defer pt.deinit(s.gpa);
        if (s.first_frame_start_ms) |ms| pt.print(s.gpa, "first_frame_start_unix_ms: {d:.1}\n", .{unixAt(ms)}) catch {};
        if (processToMainMs()) |ms| pt.print(s.gpa, "phase_process_to_main_ms: {d:.1}\n", .{ms}) catch {};
        for (phase_names[0..n_phases], phase_at[0..n_phases]) |name, at| pt.print(s.gpa, "phase_{s}_ms: {d:.1}\n", .{ name, at }) catch {};
        for (msg_stats[0..n_msg]) |m| if (m.ms >= 0.3) pt.print(s.gpa, "msg_d{d}_{x:0>4}_ms: {d:.1}\nmsg_d{d}_{x:0>4}_n: {d}\n", .{ m.depth, m.msg, m.ms, m.depth, m.msg, m.n }) catch {};
        pt.appendSlice(s.gpa, "\n") catch {};
        writeReport(s.io, s.out, pt.items);
        s.done = true;
    }

    /// scroll / scroll-grid 滚到底以后：写报告（格式见文件开头）。
    pub fn reportScroll(s: *Startup, entries: usize, foreground: bool) void {
        var text: std.ArrayList(u8) = .empty;
        defer text.deinit(s.gpa);
        const a = s.gpa;
        text.print(a, "== zfe bench {t}\nentries: {d}\nmode: {s}\nforeground: {d}\n", .{ s.mode, entries, if (s.mode == .scroll) "Scroll" else "ScrollGrid", @intFromBool(foreground) }) catch {};
        // 慢帧（超过 33 ms）逐个列出：第几帧、帧间隔、CPU、EndDraw，看它们是不是集中在某处、慢在哪一段
        text.appendSlice(a, "slow_frames:") catch {};
        var listed: usize = 0;
        for (s.scroll_frames.items, 0..) |f, i| {
            if (f <= 33.4 or listed == 24) continue;
            listed += 1;
            const cpu = if (i < s.scroll_cpu.items.len) s.scroll_cpu.items[i] else 0;
            const pr = if (i < s.scroll_present.items.len) s.scroll_present.items[i] else 0;
            text.print(a, " #{d}={d:.0}/{d:.1}/{d:.1}", .{ i, f, cpu, pr }) catch {};
        }
        text.appendSlice(a, "\n") catch {};
        statsLine(&text, a, "loading_frames", s.loading_frames.items);
        statsLine(&text, a, "scroll_frames", s.scroll_frames.items);
        var over: usize = 0;
        for (s.scroll_frames.items) |f| {
            if (f > 33.4) over += 1;
        }
        text.print(a, "scroll_frames_over_33ms: {d}\n", .{over}) catch {};
        statsLine(&text, a, "frame_cpu", s.scroll_cpu.items);
        statsLine(&text, a, "frame_text", s.scroll_text.items);
        statsLine(&text, a, "frame_icon", s.scroll_icon.items);
        statsLine(&text, a, "text_layouts_built", s.scroll_misses.items);
        statsLine(&text, a, "frame_rows", s.scroll_rows.items);
        statsLine(&text, a, "frame_present", s.scroll_present.items);
        statsLine(&text, a, "frame_cells", s.scroll_cells.items);
        // 单值键：脚本直接读
        const iv = s.scroll_frames.items;
        const cpu = s.scroll_cpu.items;
        std.mem.sort(f64, iv, {}, std.sort.asc(f64));
        std.mem.sort(f64, cpu, {}, std.sort.asc(f64));
        const tx = s.scroll_text.items;
        const ic = s.scroll_icon.items;
        const ms = s.scroll_misses.items;
        std.mem.sort(f64, tx, {}, std.sort.asc(f64));
        std.mem.sort(f64, ic, {}, std.sort.asc(f64));
        std.mem.sort(f64, ms, {}, std.sort.asc(f64));
        const rw = s.scroll_rows.items;
        const pr = s.scroll_present.items;
        std.mem.sort(f64, rw, {}, std.sort.asc(f64));
        std.mem.sort(f64, pr, {}, std.sort.asc(f64));
        const ce = s.scroll_cells.items;
        std.mem.sort(f64, ce, {}, std.sort.asc(f64));
        if (ce.len > 0) text.print(a, "frame_cells_ms: {d:.2}\n", .{pct(ce, 0.5)}) catch {};
        if (tx.len > 0 and ic.len > 0 and ms.len > 0 and rw.len > 0 and pr.len > 0) text.print(a,
            \\frame_text_ms: {d:.2}
            \\frame_icon_ms: {d:.2}
            \\text_layouts_built: {d:.0}
            \\frame_rows_ms: {d:.2}
            \\frame_present_ms: {d:.2}
            \\
        , .{ pct(tx, 0.5), pct(ic, 0.5), pct(ms, 0.5), pct(rw, 0.5), pct(pr, 0.5) }) catch {};
        if (iv.len > 0 and cpu.len > 0) text.print(a,
            \\scroll_frame_count: {d}
            \\scroll_interval_p50_ms: {d:.2}
            \\scroll_interval_p95_ms: {d:.2}
            \\scroll_interval_p99_ms: {d:.2}
            \\scroll_interval_max_ms: {d:.2}
            \\scroll_over_33ms: {d}
            \\frame_cpu_ms: {d:.2}
            \\frame_cpu_p90_ms: {d:.2}
            \\peak_working_set_bytes: {d}
            \\
        , .{ iv.len, pct(iv, 0.5), pct(iv, 0.95), pct(iv, 0.99), iv[iv.len - 1], over, pct(cpu, 0.5), pct(cpu, 0.9), peakWorkingSet() orelse 0 }) catch {};
        text.append(a, '\n') catch {};
        writeReport(s.io, s.out, text.items);
        s.done = true;
    }
};

/// 已排好序的样本取百分位（和 Arke 的 stats 一样：下标 round((n - 1) × p)）。
fn pct(sorted: []const f64, p: f64) f64 {
    const i: usize = @intFromFloat(@round(@as(f64, @floatFromInt(sorted.len - 1)) * p));
    return sorted[i];
}

/// 和 Arke 的 stats() 同一格式：`name: n=… avg=… p50=… p95=… p99=… max=…`
fn statsLine(text: *std.ArrayList(u8), a: std.mem.Allocator, name: []const u8, samples: []const f64) void {
    if (samples.len == 0) {
        text.print(a, "{s}: n=0\n", .{name}) catch {};
        return;
    }
    const v = a.dupe(f64, samples) catch return;
    defer a.free(v);
    std.mem.sort(f64, v, {}, std.sort.asc(f64));
    var sum: f64 = 0;
    for (v) |x| sum += x;
    text.print(a, "{s}: n={d} avg={d:.2} p50={d:.2} p95={d:.2} p99={d:.2} max={d:.2}\n", .{
        name, v.len, sum / @as(f64, @floatFromInt(v.len)), pct(v, 0.5), pct(v, 0.95), pct(v, 0.99), v[v.len - 1],
    }) catch {};
}
