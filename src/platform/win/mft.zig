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
pub fn build(gpa: std.mem.Allocator, vol: windows.HANDLE, ix: *core.index.Index, high_usn: i64) !BuildResult {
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
                try ix.addUnaligned(gpa, frn, parent, attrs, name);
                res.records += 1;
            }
            off += rlen;
        }
        if (next == in.start_frn) return res; // 没有前进：防止死循环
        in.start_frn = next;
    }
}
