//! 目录枚举：直接用 NT 原生 API，绕开 FindFirstFileW / FindNextFileW。
//!
//! 为什么更快：
//!   * FindNextFileW 每次只把一个条目拷进 WIN32_FIND_DATAW（固定 592 字节，含 MAX_PATH 文件名数组），
//!     这里一次系统调用就拿到 64 KiB 的原始条目（通常几百个），直接从内核缓冲区解析。
//!   * 用 FileFullDirectoryInformation，不查询 8.3 短文件名（同 FindExInfoBasic 的优化）。
//!   * 路径在我们这边一次性转成 NT 路径（\??\C:\...），不经过 Win32 的 DOS 路径解析。
//!   * 名字保持 UTF-16 存进连续池，不做 UTF-8 转换。
//! 参考：MS 文档 NtQueryDirectoryFile / FILE_FULL_DIR_INFORMATION；Zig 标准库 Io/Threaded.zig 的
//! dirOpenDirWindows / dirReadWindows（同样用 NtCreateFile + NtQueryDirectoryFile）。

const std = @import("std");
const windows = std.os.windows;
const ntdll = windows.ntdll;
const core = @import("core");
const dirinfo = core.dirinfo;
const entries = core.entries;

/// 每次 NtQueryDirectoryFile 的缓冲区大小。单个条目最大约 68 + 255*2 字节，64 KiB 一次能装几百个。
pub const buffer_size = 64 * 1024;

pub const Error = error{
    FileNotFound,
    AccessDenied,
    NotDir,
    BadPathName,
    NameTooLong,
    Canceled,
    Corrupt,
    OutOfMemory,
    Unexpected,
};

/// 用于在用户切换目录时中止一个仍在进行的大目录扫描。
pub const Cancel = struct {
    current: *const std.atomic.Value(u32),
    mine: u32,

    fn requested(c: Cancel) bool {
        return c.current.load(.monotonic) != c.mine;
    }
};

/// 扫描 `nt_path`（必须是 NT 路径，如 `\??\C:\Windows`）下的全部条目，追加到 `list`。
/// `buf` 由调用方提供（每个扫描线程复用一块），不在这里分配。
pub fn scan(
    gpa: std.mem.Allocator,
    nt_path: []const u16,
    list: *entries.List,
    buf: *align(8) [buffer_size]u8,
    cancel: Cancel,
) Error!void {
    return scanImpl(gpa, nt_path, list, buf, cancel, null);
}

pub fn scanDirectories(gpa: std.mem.Allocator, nt_path: []const u16, list: *entries.List, buf: *align(8) [buffer_size]u8, cancel: Cancel, filter: dirinfo.DirectoryFilter) Error!void {
    return scanImpl(gpa, nt_path, list, buf, cancel, filter);
}

fn scanImpl(gpa: std.mem.Allocator, nt_path: []const u16, list: *entries.List, buf: *align(8) [buffer_size]u8, cancel: Cancel, filter: ?dirinfo.DirectoryFilter) Error!void {
    if (nt_path.len * 2 > std.math.maxInt(u16)) return error.NameTooLong;

    var handle: windows.HANDLE = undefined;
    var iosb: windows.IO_STATUS_BLOCK = undefined;
    var name = windows.UNICODE_STRING.init(nt_path);
    const attr: windows.OBJECT.ATTRIBUTES = .{ .ObjectName = &name };

    switch (ntdll.NtOpenFile(
        &handle,
        .{
            .SPECIFIC = .{ .FILE_DIRECTORY = .{ .LIST = true } },
            .STANDARD = .{ .SYNCHRONIZE = true }, // 同步 I/O 必须带 SYNCHRONIZE
        },
        &attr,
        &iosb,
        .VALID_FLAGS, // 读/写/删除全共享：不妨碍别的程序
        .{
            .DIRECTORY_FILE = true,
            .IO = .SYNCHRONOUS_NONALERT,
            // 管理员/备份操作员可以列出 ACL 不允许的目录（和资源管理器以管理员运行时一致）
            .OPEN_FOR_BACKUP_INTENT = true,
        },
    )) {
        .SUCCESS => {},
        .OBJECT_NAME_NOT_FOUND, .OBJECT_PATH_NOT_FOUND, .NO_SUCH_FILE, .NO_SUCH_DEVICE => return error.FileNotFound,
        .ACCESS_DENIED => return error.AccessDenied,
        .NOT_A_DIRECTORY => return error.NotDir,
        .OBJECT_NAME_INVALID => return error.BadPathName,
        else => |rc| return windows.unexpectedStatus(rc),
    }
    defer windows.CloseHandle(handle);

    var restart = true;
    while (true) {
        if (cancel.requested()) return error.Canceled;
        const rc = ntdll.NtQueryDirectoryFile(
            handle,
            null,
            null,
            null,
            &iosb,
            buf,
            buffer_size,
            dirinfo.info_class,
            .FALSE, // ReturnSingleEntry：要尽可能多
            null, // 不过滤
            .fromBool(restart),
        );
        restart = false;
        switch (rc) {
            .SUCCESS => {},
            .NO_MORE_FILES => return,
            .ACCESS_DENIED => return error.AccessDenied,
            else => return windows.unexpectedStatus(rc),
        }
        // 文档：成功但 Information == 0 表示缓冲区连一个条目都放不下；64 KiB 不会发生，当作结束处理。
        if (iosb.Information == 0) return;
        const batch = buf[0..iosb.Information];
        if (filter) |f| try dirinfo.appendDirectories(list, gpa, batch, f) else try dirinfo.appendAll(list, gpa, batch);
    }
}
