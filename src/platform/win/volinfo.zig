//! 卷信息：卷标、总容量、可用空间（“此电脑”的容量条和“可用空间”列）。
//!
//! 资源管理器那边是 GetVolumeInformationW（卷标）+ GetDiskFreeSpaceExW（容量）两个调用、各给一次根目录路径。
//! 我们打开根目录一次，用 NtQueryVolumeInformationFile 查两次（FileFsVolumeInformation、
//! FileFsFullSizeInformation）。两种做法在基准第 23 节里比过；`queryWin32` 留着给基准用。
//!
//! 可用空间取“调用者可用”的那个数（CallerAvailableAllocationUnits），和 GetDiskFreeSpaceExW 的
//! lpFreeBytesAvailableToCaller 一样：开了磁盘配额时是当前用户还能用的空间。
//! 网络驱动器断开、光驱没放盘时这些调用可能等很久，所以界面在后台线程里调（ui/drivesview.zig）。

const std = @import("std");
const windows = std.os.windows;
const ntdll = windows.ntdll;
const nt = @import("nt.zig");
const win32 = @import("win32.zig");

pub const Info = struct {
    label: [32]u16 = undefined,
    label_len: u8 = 0,
    total: u64 = 0,
    free: u64 = 0,

    pub fn labelSlice(i: *const Info) []const u16 {
        return i.label[0..i.label_len];
    }

    fn setLabel(i: *Info, l: []const u16) void {
        const n = @min(l.len, i.label.len);
        @memcpy(i.label[0..n], l[0..n]);
        i.label_len = @intCast(n);
    }
};

/// ntddk.h 的 FILE_FS_VOLUME_INFORMATION（VolumeLabel 从偏移 18 开始）。
const FsVolume = extern struct {
    creation_time: i64,
    serial: u32,
    label_len: u32, // 字节
    supports_objects: u8,
    label: [1]u16,
};

/// ntddk.h 的 FILE_FS_FULL_SIZE_INFORMATION。
const FsFullSize = extern struct {
    total_units: i64,
    caller_available_units: i64,
    actual_available_units: i64,
    sectors_per_unit: u32,
    bytes_per_sector: u32,
};

comptime {
    std.debug.assert(@offsetOf(FsVolume, "label") == 18);
    std.debug.assert(@sizeOf(FsFullSize) == 32);
}

/// `letter` 是盘符（'A'…'Z'）。打不开或查不到容量时返回 null（光驱没盘、网络盘断开）。
pub fn query(letter: u16) ?Info {
    const path = [_]u16{ '\\', '?', '?', '\\', letter, ':', '\\' };
    const h = switch (nt.open(null, &path, .{ .SPECIFIC = .{ .FILE_DIRECTORY = .{ .READ_ATTRIBUTES = true } } }, .OPEN, .{ .dir = true }, .{})) {
        .ok => |h| h,
        .err => return null,
    };
    defer nt.close(h);
    var info: Info = .{};
    var iosb: windows.IO_STATUS_BLOCK = undefined;
    var sz: FsFullSize = undefined;
    if (ntdll.NtQueryVolumeInformationFile(h, &iosb, &sz, @sizeOf(FsFullSize), .FullSize) != .SUCCESS) return null;
    const unit: u64 = @as(u64, sz.sectors_per_unit) * sz.bytes_per_sector;
    info.total = @as(u64, @bitCast(sz.total_units)) *% unit;
    info.free = @as(u64, @bitCast(sz.caller_available_units)) *% unit;
    // 卷标最长 32 个字符；缓冲区不够时返回 BUFFER_OVERFLOW，但前面的字段和截断的卷标照样填好
    var vbuf: [@sizeOf(FsVolume) + 2 * 34]u8 align(8) = undefined;
    const rc = ntdll.NtQueryVolumeInformationFile(h, &iosb, &vbuf, vbuf.len, .Volume);
    if (rc == .SUCCESS or rc == .BUFFER_OVERFLOW) {
        const v: *const FsVolume = @ptrCast(&vbuf);
        const max_chars = (vbuf.len - @offsetOf(FsVolume, "label")) / 2;
        const n = @min(v.label_len / 2, max_chars);
        const chars: [*]const u16 = @ptrCast(@alignCast(&vbuf[@offsetOf(FsVolume, "label")]));
        info.setLabel(chars[0..n]);
    }
    return info;
}

/// 原生做法（基准对照）：GetVolumeInformationW + GetDiskFreeSpaceExW。
pub fn queryWin32(letter: u16) ?Info {
    const root = [_:0]u16{ letter, ':', '\\' };
    var info: Info = .{};
    var free: u64 = 0;
    var total: u64 = 0;
    if (!win32.GetDiskFreeSpaceExW(&root, &free, &total, null).toBool()) return null;
    info.total = total;
    info.free = free;
    var name: [34]u16 = undefined;
    if (win32.GetVolumeInformationW(&root, &name, name.len, null, null, null, null, 0).toBool()) {
        info.setLabel(name[0 .. std.mem.indexOfScalar(u16, &name, 0) orelse 0]);
    }
    return info;
}

/// 资源管理器的格式：“120 GB 可用，共 476 GB”。
pub fn freeOfTotal(buf: *[64]u16, info: *const Info) []const u16 {
    const format = @import("core").format;
    var a: [40]u16 = undefined;
    var b: [40]u16 = undefined;
    const fa = format.sizeColumn(&a, info.free);
    const fb = format.sizeColumn(&b, info.total);
    const mid = std.unicode.utf8ToUtf16LeStringLiteral(" 可用，共 ");
    var n: usize = 0;
    for ([_][]const u16{ fa, mid, fb }) |part| {
        const k = @min(part.len, buf.len - n);
        @memcpy(buf[n..][0..k], part[0..k]);
        n += k;
    }
    return buf[0..n];
}
