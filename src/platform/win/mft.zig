//! 从 NTFS 的 MFT 一次读出整卷所有文件名（FSCTL_ENUM_USN_DATA），建 core/index.zig 的索引。
//!
//! 这是 Everything 一类工具秒搜的做法：不逐个文件夹枚举，而是直接按 MFT 记录顺序批量读，
//! 每条记录只有 FRN、父 FRN、属性和名字。要以管理员身份打开卷（\\.\C:），只适用于 NTFS。
//!
//! 文档（learn.microsoft.com，FSCTL_ENUM_USN_DATA / MFT_ENUM_DATA_V0 / USN_RECORD_V2）写明了的：
//!   * 卷句柄用 CreateFile("\\.\X:") 打开，卷必须是 NTFS；
//!   * 第一次 StartFileReferenceNumber 填 0，每次调用把下一次的起点放在输出缓冲区的第一项，
//!     之后的调用要用这个值；
//!   * 只返回最后一次变更的 USN 落在 [LowUsn, HighUsn] 里的记录；
//!   * 记录按 RecordLength 前进，版本看 MajorVersion（2 = USN_RECORD_V2，3 = V3 的 128 位 FRN）。
//! 文档没写的（结束时的错误码、日志没开时会怎样）这里不假设：遇到任何错误都停下并把错误码交给调用方，
//! 基准第 11 节把 CI 上的实际结果打印出来。
//! 常量按 Zig 自带 mingw-w64 的 winioctl.h（CTL_CODE(FILE_DEVICE_FILE_SYSTEM=9, 函数号, 方法, FILE_ANY_ACCESS)）算出。

const std = @import("std");
const core = @import("core");
const win32 = @import("win32.zig");
const indexfile = @import("indexfile.zig");
const windows = std.os.windows;

/// CTL_CODE(9, 44, METHOD_NEITHER, 0)
pub const FSCTL_ENUM_USN_DATA: u32 = (9 << 16) | (44 << 2) | 3;
/// CTL_CODE(9, 61, METHOD_BUFFERED, 0)
pub const FSCTL_QUERY_USN_JOURNAL: u32 = (9 << 16) | (61 << 2) | 0;

pub extern "kernel32" fn DeviceIoControl(windows.HANDLE, u32, ?*const anyopaque, u32, ?*anyopaque, u32, ?*u32, ?*anyopaque) callconv(.winapi) win32.BOOL;

comptime {
    std.debug.assert(FSCTL_ENUM_USN_DATA == 0x000900B3);
    std.debug.assert(FSCTL_QUERY_USN_JOURNAL == 0x000900F4);
}

/// MFT_ENUM_DATA_V0
const EnumData = extern struct { start_frn: u64, low_usn: i64, high_usn: i64 };

/// USN_JOURNAL_DATA_V0
pub const Journal = extern struct {
    id: u64,
    first_usn: i64,
    next_usn: i64,
    lowest_valid_usn: i64,
    max_usn: i64,
    max_size: u64,
    allocation_delta: u64,
};

/// 打开卷（`letter` 是 'C' 这样的盘符）。不是管理员会失败（返回 Win32 错误码）。
pub fn openVolume(letter: u16) union(enum) { ok: windows.HANDLE, err: u32 } {
    var path = [_:0]u16{ '\\', '\\', '.', '\\', letter, ':' };
    const h = win32.CreateFileW(&path, win32.GENERIC_READ, 0x3, null, win32.OPEN_EXISTING, 0, null);
    if (h == win32.INVALID_HANDLE_VALUE) return .{ .err = @backingInt(windows.GetLastError()) };
    return .{ .ok = h };
}

pub fn queryJournal(vol: windows.HANDLE) union(enum) { ok: Journal, err: u32 } {
    var j: Journal = undefined;
    var got: u32 = 0;
    if (!DeviceIoControl(vol, FSCTL_QUERY_USN_JOURNAL, null, 0, &j, @sizeOf(Journal), &got, null).toBool())
        return .{ .err = @backingInt(windows.GetLastError()) };
    return .{ .ok = j };
}

pub const BuildResult = struct {
    records: usize = 0,
    calls: usize = 0,
    /// 停下时的 Win32 错误码（正常读完也会以某个错误码结束，具体是哪个见基准输出）
    last_error: u32 = 0,
};

/// 把整卷的文件名读进 `ix`（之后调用 ix.finish）。`high_usn` 用日志的 NextUsn，没有日志时用最大值。
pub fn build(gpa: std.mem.Allocator, vol: windows.HANDLE, ix: *core.index.Builder, high_usn: i64) !BuildResult {
    const buf = try gpa.alignedAlloc(u8, .@"8", 1 << 20);
    defer gpa.free(buf);
    var in: EnumData = .{ .start_frn = 0, .low_usn = 0, .high_usn = high_usn };
    var res: BuildResult = .{};
    while (true) {
        var got: u32 = 0;
        res.calls += 1;
        if (!DeviceIoControl(vol, FSCTL_ENUM_USN_DATA, &in, @sizeOf(EnumData), buf.ptr, @intCast(buf.len), &got, null).toBool()) {
            res.last_error = @backingInt(windows.GetLastError());
            return res;
        }
        if (got < 8) return res;
        const next = std.mem.readInt(u64, buf[0..8], .little);
        var off: usize = 8;
        while (off + 60 <= got) {
            const rec = buf[off..got];
            const rlen = std.mem.readInt(u32, rec[0..4], .little);
            if (rlen < 60 or rlen > rec.len) break;
            const major = std.mem.readInt(u16, rec[4..6], .little);
            // V2：FRN@8 父@16 属性@52 名长@56 名偏移@58；V3：FRN(128)@8 父(128)@24 属性@68 名长@72 名偏移@74
            const frn, const parent, const attrs, const nlen, const noff = switch (major) {
                2 => .{
                    std.mem.readInt(u64, rec[8..16], .little),
                    std.mem.readInt(u64, rec[16..24], .little),
                    std.mem.readInt(u32, rec[52..56], .little),
                    std.mem.readInt(u16, rec[56..58], .little),
                    std.mem.readInt(u16, rec[58..60], .little),
                },
                3 => if (rlen >= 76) .{
                    std.mem.readInt(u64, rec[8..16], .little),
                    std.mem.readInt(u64, rec[24..32], .little),
                    std.mem.readInt(u32, rec[68..72], .little),
                    std.mem.readInt(u16, rec[72..74], .little),
                    std.mem.readInt(u16, rec[74..76], .little),
                } else break,
                else => {
                    off += rlen;
                    continue;
                },
            };
            if (@as(usize, noff) + nlen <= rlen and nlen % 2 == 0) {
                const name: []align(1) const u16 = @ptrCast(rec[noff..][0..nlen]);
                try ix.add(gpa, frn, parent, attrs, name);
                res.records += 1;
            }
            off += rlen;
        }
        if (next == in.start_frn) return res; // 没有前进：防止死循环
        in.start_frn = next;
    }
}

// ---------------------------------------------------------------- 跟着 USN 日志更新

/// CTL_CODE(9, 46, METHOD_NEITHER, 0)
pub const FSCTL_READ_USN_JOURNAL: u32 = (9 << 16) | (46 << 2) | 3;
comptime {
    std.debug.assert(FSCTL_READ_USN_JOURNAL == 0x000900BB);
}

/// READ_USN_JOURNAL_DATA_V0
const ReadData = extern struct {
    start_usn: i64,
    reason_mask: u32,
    return_only_on_close: u32,
    timeout: u64,
    bytes_to_wait_for: u64,
    journal_id: u64,
};

const USN_REASON_FILE_CREATE = 0x100;
const USN_REASON_FILE_DELETE = 0x200;
const USN_REASON_RENAME_OLD_NAME = 0x1000;
const USN_REASON_RENAME_NEW_NAME = 0x2000;
const USN_REASON_BASIC_INFO_CHANGE = 0x8000;

pub const ApplyResult = struct { next_usn: i64, changes: usize, err: u32 = 0 };

/// 读 `from` 之后的日志并更新 `ix`（调用方持有写锁）。
/// 文档（READ_USN_JOURNAL_DATA_V0）：BytesToWaitFor 为 0 时读到日志末尾直接返回，不阻塞；
/// 返回的下一个 USN 等于传入的 StartUsn 说明没有新记录。
pub fn applyJournal(gpa: std.mem.Allocator, vol: windows.HANDLE, journal_id: u64, from: i64, ix: *core.index.Index, buf: []align(8) u8) !ApplyResult {
    var in: ReadData = .{
        .start_usn = from,
        .reason_mask = USN_REASON_FILE_CREATE | USN_REASON_FILE_DELETE | USN_REASON_RENAME_OLD_NAME | USN_REASON_RENAME_NEW_NAME | USN_REASON_BASIC_INFO_CHANGE,
        .return_only_on_close = 0,
        .timeout = 0,
        .bytes_to_wait_for = 0,
        .journal_id = journal_id,
    };
    var res: ApplyResult = .{ .next_usn = from, .changes = 0 };
    var rounds: usize = 0;
    while (rounds < 64) : (rounds += 1) {
        var got: u32 = 0;
        if (!DeviceIoControl(vol, FSCTL_READ_USN_JOURNAL, &in, @sizeOf(ReadData), buf.ptr, @intCast(buf.len), &got, null).toBool()) {
            res.err = @backingInt(windows.GetLastError());
            return res;
        }
        if (got < 8) return res;
        const next = std.mem.readInt(i64, buf[0..8], .little);
        var off: usize = 8;
        while (off + 60 <= got) {
            const rec = buf[off..got];
            const rlen = std.mem.readInt(u32, rec[0..4], .little);
            if (rlen < 60 or rlen > rec.len) break;
            const major = std.mem.readInt(u16, rec[4..6], .little);
            if (major == 2) {
                const frn = std.mem.readInt(u64, rec[8..16], .little);
                const parent = std.mem.readInt(u64, rec[16..24], .little);
                const reason = std.mem.readInt(u32, rec[40..44], .little);
                const attrs = std.mem.readInt(u32, rec[52..56], .little);
                const nlen = std.mem.readInt(u16, rec[56..58], .little);
                const noff = std.mem.readInt(u16, rec[58..60], .little);
                if (@as(usize, noff) + nlen <= rlen and nlen % 2 == 0) {
                    const name: []align(1) const u16 = @ptrCast(rec[noff..][0..nlen]);
                    if (reason & USN_REASON_FILE_DELETE != 0) {
                        try ix.remove(gpa, frn);
                    } else if (reason & USN_REASON_RENAME_OLD_NAME != 0 and reason & USN_REASON_RENAME_NEW_NAME == 0) {
                        // 改名 / 移动的前一半（旧名字）：不删，等后一半（新名字）就地更新，
                        // 这样文件夹改名以后，里面的条目还指着同一条
                    } else {
                        try ix.upsert(gpa, frn, parent, attrs, name);
                    }
                    res.changes += 1;
                }
            }
            off += rlen;
        }
        res.next_usn = next;
        if (next == in.start_usn) return res;
        in.start_usn = next;
    }
    return res;
}

// ---------------------------------------------------------------- 全局：每个本地 NTFS 卷一个索引

pub const Volume = struct {
    letter: u16,
    handle: windows.HANDLE,
    /// 卷序列号：确认搜索根真在这个卷上（路径可能经过目录联接到了别的卷）
    serial: u32,
    lock: win32.SRWLOCK = .{},
    ix: core.index.Index = .{},
    ready: std.atomic.Value(bool) = .init(false),
    journal_id: u64 = 0,
    next_usn: i64 = 0,
    /// 日志可用，索引会跟着变化更新
    live: bool = false,
    /// 索引的前一段映射着的文件（没存成文件时为 null，前一段在堆上）
    mapped: ?indexfile.Mapped = null,
    /// 文件的代数（两个槽轮流写，载入时取大的）
    generation: u64 = 0,

    /// 读完日志里还没处理的变化（拿写锁）。搜索前调用一次，刚建的文件马上就能搜到。
    pub fn sync(v: *Volume, gpa: std.mem.Allocator, buf: []align(8) u8) void {
        win32.AcquireSRWLockExclusive(&v.lock);
        defer win32.ReleaseSRWLockExclusive(&v.lock);
        if (!v.live) return;
        const r = applyJournal(gpa, v.handle, v.journal_id, v.next_usn, &v.ix, buf) catch ApplyResult{ .next_usn = v.next_usn, .changes = 0, .err = 1 };
        v.next_usn = r.next_usn;
        // 日志被删除 / 重建（ID 变了）或记录已被覆盖：不再更新，搜索退回枚举
        if (r.err != 0) v.live = false;
    }

    pub fn lockShared(v: *Volume) void {
        win32.AcquireSRWLockShared(&v.lock);
    }
    pub fn unlockShared(v: *Volume) void {
        win32.ReleaseSRWLockShared(&v.lock);
    }
};

var volumes: [26]std.atomic.Value(?*Volume) = @splat(.init(null));
var started = std.atomic.Value(bool).init(false);

/// 盘符对应的已建好的索引（还没建好、不是 NTFS、没有管理员权限都返回 null）。
pub fn volumeFor(letter: u16) ?*Volume {
    const up = if (letter >= 'a' and letter <= 'z') letter - 32 else letter;
    if (up < 'A' or up > 'Z') return null;
    const v = volumes[up - 'A'].load(.acquire) orelse return null;
    return if (v.ready.load(.acquire)) v else null;
}

/// 启动后台线程：给每个本地 NTFS 卷建索引，之后每秒读一次 USN 日志。只会启动一次。
pub fn startIndexing(gpa: std.mem.Allocator) void {
    if (started.swap(true, .acq_rel)) return;
    const t = std.Thread.spawn(.{ .stack_size = 512 * 1024 }, indexThread, .{gpa}) catch return;
    t.detach();
}

/// 本地 NTFS 卷返回卷序列号。
fn localNtfs(letter: u16) ?u32 {
    var root = [_:0]u16{ letter, ':', '\\' };
    if (win32.GetDriveTypeW(&root) != win32.DRIVE_FIXED) return null;
    var fs: [16]u16 = undefined;
    var serial: u32 = 0;
    if (!win32.GetVolumeInformationW(&root, null, 0, &serial, null, null, &fs, fs.len).toBool()) return null;
    const n = std.mem.indexOfScalar(u16, &fs, 0) orelse return null;
    if (!std.mem.eql(u16, fs[0..n], &[_]u16{ 'N', 'T', 'F', 'S' })) return null;
    return serial;
}

/// 从头建一个卷的索引：读 MFT，`path` 不为 null 时存成文件再映射回来（堆上那份随即释放）。
/// 存不了或映射不了就留在堆上（mapped 为 null）。
pub const Built = struct {
    ix: core.index.Index,
    mapped: ?indexfile.Mapped = null,
    result: BuildResult,
    file_bytes: usize = 0,
};

pub fn buildMapped(gpa: std.mem.Allocator, vol: windows.HANDLE, high: i64, path: ?[*:0]const u16, hdr: core.index.Index.Header) !Built {
    var b: core.index.Builder = .{};
    defer b.deinit(gpa);
    const res = try build(gpa, vol, &b, high);
    var ix = try b.finish(gpa);
    errdefer ix.deinit(gpa);
    if (path) |p| if (indexfile.save(p, &ix, hdr)) {
        if (indexfile.map(p)) |m| {
            // 刚写的文件不逐项检查（那样会把每一页都读一遍）
            if (core.index.Index.attach(m.bytes(), false)) |mix| {
                ix.deinit(gpa);
                return .{ .ix = mix, .mapped = m, .result = res, .file_bytes = m.len };
            }
            m.close();
        }
    };
    return .{ .ix = ix, .result = res };
}

/// 两个槽里已存的文件的最大代数（没有返回 0）。
fn savedGeneration(serial: u32) u64 {
    var g: u64 = 0;
    for ([_]u1{ 0, 1 }) |slot| {
        var pb: [300]u16 = undefined;
        const p = indexfile.slotPath(&pb, serial, slot) orelse continue;
        if (indexfile.peekHeader(p)) |h| if (h.volume_serial == serial) {
            g = @max(g, h.generation);
        };
    }
    return g;
}

/// 读日志直到读完（载入旧索引后补上关掉期间的变化）。出错返回 null。
fn catchUp(gpa: std.mem.Allocator, vol: windows.HANDLE, journal_id: u64, from: i64, ix: *core.index.Index, changes: *usize) ?i64 {
    const buf = gpa.alignedAlloc(u8, .@"8", 256 * 1024) catch return null;
    defer gpa.free(buf);
    var next = from;
    while (true) {
        const r = applyJournal(gpa, vol, journal_id, next, ix, buf) catch return null;
        if (r.err != 0) return null;
        changes.* += r.changes;
        if (r.next_usn == next) return next;
        next = r.next_usn;
    }
}

/// 载入之前存的索引：两个槽里取代数大、卷和日志都对得上、还能接着读日志的那个，读日志补上变化。
/// 返回补上的变化数；没有能用的返回 null。
fn loadSaved(gpa: std.mem.Allocator, v: *Volume, j: Journal) ?usize {
    var best: ?struct { slot: u1, h: core.index.Index.Header } = null;
    for ([_]u1{ 0, 1 }) |slot| {
        var pb: [300]u16 = undefined;
        const p = indexfile.slotPath(&pb, v.serial, slot) orelse continue;
        const h = indexfile.peekHeader(p) orelse continue;
        if (h.volume_serial != v.serial or h.journal_id != j.id) continue;
        // 日志被截掉了一段（存的位置之前的记录已经没了）就补不上
        if (h.next_usn < j.first_usn or h.next_usn < j.lowest_valid_usn or h.next_usn > j.next_usn) continue;
        if (best == null or h.generation > best.?.h.generation) best = .{ .slot = slot, .h = h };
    }
    const b = best orelse return null;
    var pb: [300]u16 = undefined;
    const p = indexfile.slotPath(&pb, v.serial, b.slot) orelse return null;
    const m = indexfile.map(p) orelse return null;
    var ix = core.index.Index.attach(m.bytes(), true) orelse {
        m.close();
        return null;
    };
    var changes: usize = 0;
    const next = catchUp(gpa, v.handle, j.id, b.h.next_usn, &ix, &changes) orelse {
        ix.deinit(gpa);
        m.close();
        return null;
    };
    v.ix = ix;
    v.mapped = m;
    v.next_usn = next;
    v.generation = b.h.generation;
    return changes;
}

/// 重新从 MFT 建，存进另一个槽，换下正在用的（拿写锁）。之后的变化由 sync 从建索引时的位置补上。
fn rebuild(gpa: std.mem.Allocator, v: *Volume) void {
    const j = switch (queryJournal(v.handle)) {
        .ok => |jj| jj,
        .err => return,
    };
    const gen = v.generation + 1;
    var pb: [300]u16 = undefined;
    const p = indexfile.slotPath(&pb, v.serial, @intCast(gen % 2));
    const built = buildMapped(gpa, v.handle, j.next_usn, if (p) |pp| pp.ptr else null, .{
        .volume_serial = v.serial,
        .journal_id = j.id,
        .next_usn = j.next_usn,
        .generation = gen,
    }) catch return;
    win32.AcquireSRWLockExclusive(&v.lock);
    defer win32.ReleaseSRWLockExclusive(&v.lock);
    v.ix.deinit(gpa);
    if (v.mapped) |m| m.close();
    v.ix = built.ix;
    v.mapped = built.mapped;
    v.generation = gen;
    v.journal_id = j.id;
    v.next_usn = j.next_usn;
    v.live = true;
}

fn indexThread(gpa: std.mem.Allocator) void {
    // 后台活：别和界面线程抢 CPU
    _ = win32.SetThreadPriority(win32.GetCurrentThread(), -1); // THREAD_PRIORITY_BELOW_NORMAL
    const mask = win32.GetLogicalDrives();
    var mine: [26]?*Volume = @splat(null);
    var stale: [26]bool = @splat(false);
    for (0..26) |k| {
        if (mask & (@as(u32, 1) << @intCast(k)) == 0) continue;
        const letter: u16 = @intCast('A' + k);
        const serial = localNtfs(letter) orelse continue;
        const h = switch (openVolume(letter)) {
            .ok => |hh| hh,
            .err => continue, // 不是管理员：只能用不带索引的搜索
        };
        const v = gpa.create(Volume) catch continue;
        v.* = .{ .letter = letter, .handle = h, .serial = serial };
        var journal: ?Journal = null;
        switch (queryJournal(h)) {
            .ok => |j| {
                journal = j;
                v.journal_id = j.id;
                v.next_usn = j.next_usn;
                v.live = true;
            },
            .err => {},
        }
        // 先试上次存的（几十毫秒），不行再从 MFT 建（几秒）
        const loaded = if (journal) |j| loadSaved(gpa, v, j) else null;
        if (loaded) |changes| {
            // 关掉期间变了很多：先用着，等会儿在后台重建一份紧凑的
            stale[k] = changes > 100_000 or v.ix.len() - v.ix.meta.base.len > 100_000;
        } else {
            const high: i64 = if (journal) |j| j.next_usn else std.math.maxInt(i64);
            const gen = savedGeneration(serial) + 1;
            var pb: [300]u16 = undefined;
            // 没有日志就不存文件：下次没法补上变化，存了也用不上
            const p: ?[*:0]const u16 = if (journal != null) (if (indexfile.slotPath(&pb, serial, @intCast(gen % 2))) |pp| pp.ptr else null) else null;
            const built = buildMapped(gpa, h, high, p, .{
                .volume_serial = serial,
                .journal_id = v.journal_id,
                .next_usn = high,
                .generation = gen,
            }) catch {
                gpa.destroy(v);
                continue;
            };
            v.ix = built.ix;
            v.mapped = built.mapped;
            v.generation = gen;
        }
        v.ready.store(true, .release);
        volumes[k].store(v, .release);
        mine[k] = v;
    }
    for (mine, stale) |mv, s| if (mv) |v| if (s) rebuild(gpa, v);
    const buf = gpa.alignedAlloc(u8, .@"8", 256 * 1024) catch return;
    while (true) {
        win32.Sleep(1000);
        for (mine) |mv| {
            const v = mv orelse continue;
            v.sync(gpa, buf);
        }
    }
}
