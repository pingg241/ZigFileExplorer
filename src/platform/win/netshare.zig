//! 网络共享：列出 `\\server` 上的共享（NetShareEnum，SHARE_INFO_1），映射 / 断开网络驱动器对话框。
//!
//! 资源管理器打开 `\\server` 时走 Shell 的网络命名空间；那层最后也是向服务器要共享列表。
//! 这里直接调 NetShareEnum（基准第 19 节和 Shell 枚举 `\\localhost` 对比）。
//! 结构和常量见 lmshare.h（SHARE_INFO_1、STYPE_*）、lmcons.h（MAX_PREFERRED_LENGTH）。

const std = @import("std");
const windows = std.os.windows;
const win32 = @import("win32.zig");
const lazydll = @import("lazydll.zig");

const DWORD = u32;

const SHARE_INFO_1 = extern struct {
    netname: ?[*:0]u16,
    type: DWORD,
    remark: ?[*:0]u16,
};

const STYPE_DISKTREE: DWORD = 0;
const STYPE_TEMPORARY: DWORD = 0x40000000;
const STYPE_SPECIAL: DWORD = 0x80000000;
const MAX_PREFERRED_LENGTH: DWORD = 0xFFFFFFFF;
const NERR_Success: DWORD = 0;
const ERROR_MORE_DATA: DWORD = 234;
pub const ERROR_CANCELLED: DWORD = 1223;
const RESOURCETYPE_DISK: DWORD = 1;

fn NetShareEnum(servername: ?[*:0]const u16, level: DWORD, bufptr: *?*anyopaque, prefmaxlen: DWORD, entriesread: *DWORD, totalentries: *DWORD, resume_handle: ?*DWORD) DWORD {
    const f = lazydll.Proc("netapi32.dll", "NetShareEnum", *const fn (?[*:0]const u16, DWORD, *?*anyopaque, DWORD, *DWORD, *DWORD, ?*DWORD) callconv(.winapi) DWORD).get() orelse return 50; // ERROR_NOT_SUPPORTED
    return f(servername, level, bufptr, prefmaxlen, entriesread, totalentries, resume_handle);
}
fn NetApiBufferFree(buffer: ?*anyopaque) DWORD {
    const f = lazydll.Proc("netapi32.dll", "NetApiBufferFree", *const fn (?*anyopaque) callconv(.winapi) DWORD).get() orelse return 0; // ERROR_NOT_SUPPORTED
    return f(buffer);
}
fn WNetConnectionDialog(hwnd: ?win32.HWND, dwType: DWORD) DWORD {
    const f = lazydll.Proc("mpr.dll", "WNetConnectionDialog", *const fn (?win32.HWND, DWORD) callconv(.winapi) DWORD).get() orelse return 50; // ERROR_NOT_SUPPORTED
    return f(hwnd, dwType);
}
fn WNetDisconnectDialog(hwnd: ?win32.HWND, dwType: DWORD) DWORD {
    const f = lazydll.Proc("mpr.dll", "WNetDisconnectDialog", *const fn (?win32.HWND, DWORD) callconv(.winapi) DWORD).get() orelse return 50; // ERROR_NOT_SUPPORTED
    return f(hwnd, dwType);
}

pub const Share = struct {
    name: []u16,
    /// ADMIN$、C$ 之类管理共享（STYPE_SPECIAL）：资源管理器不显示，这里标成隐藏项
    special: bool,
};

/// 列出 `server`（`\\srv`）上的磁盘共享，名字分配在 `arena` 里。打印机、IPC 等不是磁盘的跳过。
/// 失败时返回 Win32 / NERR 错误码（`error.Net`，码放在 `code`）。
pub fn list(arena: std.mem.Allocator, server: [:0]const u16, out: *std.ArrayList(Share), code: *DWORD) error{ OutOfMemory, Net }!void {
    var resume_handle: DWORD = 0;
    while (true) {
        var buf: ?*anyopaque = null;
        var read: DWORD = 0;
        var total: DWORD = 0;
        const rc = NetShareEnum(server.ptr, 1, &buf, MAX_PREFERRED_LENGTH, &read, &total, &resume_handle);
        defer if (buf != null) {
            _ = NetApiBufferFree(buf);
        };
        if (rc != NERR_Success and rc != ERROR_MORE_DATA) {
            code.* = rc;
            return error.Net;
        }
        if (buf) |b| {
            const infos: [*]const SHARE_INFO_1 = @ptrCast(@alignCast(b));
            for (infos[0..read]) |si| {
                const kind = si.type & ~(STYPE_SPECIAL | STYPE_TEMPORARY);
                if (kind != STYPE_DISKTREE) continue;
                const name = std.mem.span(si.netname orelse continue);
                if (name.len == 0) continue;
                try out.append(arena, .{ .name = try arena.dupe(u16, name), .special = si.type & STYPE_SPECIAL != 0 });
            }
        }
        if (rc != ERROR_MORE_DATA or read == 0) return;
    }
}

/// “映射网络驱动器”对话框。返回 0 = 连上了，ERROR_CANCELLED（1223）= 用户取消，其他是错误码。
pub fn connectDialog(hwnd: win32.HWND) DWORD {
    return WNetConnectionDialog(hwnd, RESOURCETYPE_DISK);
}

/// “断开网络驱动器”对话框。
pub fn disconnectDialog(hwnd: win32.HWND) DWORD {
    return WNetDisconnectDialog(hwnd, RESOURCETYPE_DISK);
}

/// 系统错误码的说明文字（UTF-8，去掉结尾换行）；系统没有这个码的文字（NERR_* 在 netmsg.dll 里）返回空。
pub fn errorText(code: DWORD, out: []u8) []const u8 {
    var w: [256]u16 = undefined;
    const n = win32.FormatMessageW(win32.FORMAT_MESSAGE_FROM_SYSTEM | win32.FORMAT_MESSAGE_IGNORE_INSERTS, null, code, 0, &w, w.len, null);
    if (n == 0) return out[0..0];
    const s = std.mem.trimEnd(u16, w[0..n], &.{ '\r', '\n', ' ', '.', 0x3002 });
    const m = std.unicode.utf16LeToUtf8(out, s) catch return out[0..0];
    return out[0..m];
}

test {
    _ = windows;
}
