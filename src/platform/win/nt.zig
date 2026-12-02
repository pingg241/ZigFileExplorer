//! 薄薄一层 NT 文件 API 封装：按“相对于一个已打开目录句柄的名字”打开 / 创建 / 删除。
//!
//! 为什么用相对句柄：NtCreateFile 的 OBJECT_ATTRIBUTES.RootDirectory 给了父目录句柄后，
//! 对象管理器和文件系统只解析一个名字分量，不用每次从盘符开始逐级查找整条路径；
//! 也不经过 Win32 的 DOS 路径转换（RtlDosPathNameToNtPathName）。深目录树里每次操作都省掉一截。

const std = @import("std");
const windows = std.os.windows;
const ntdll = windows.ntdll;

pub const HANDLE = windows.HANDLE;
pub const NTSTATUS = windows.NTSTATUS;

/// NtCreateFile 的 CreateOptions 里我们会用到的几个开关（其余固定为同步 I/O）。
pub const Opts = struct {
    /// FILE_DIRECTORY_FILE：必须是目录
    dir: bool = false,
    /// FILE_NON_DIRECTORY_FILE：必须不是目录
    non_dir: bool = false,
    /// FILE_OPEN_REPARSE_POINT：打开链接本身，不跟随
    no_follow: bool = false,
    /// FILE_OPEN_FOR_BACKUP_INTENT：管理员/备份操作员绕过 ACL（和以管理员运行的资源管理器一致）
    backup: bool = false,
};

pub const OpenResult = union(enum) {
    ok: HANDLE,
    err: NTSTATUS,
};

/// `root` 为 null 时 `name` 必须是完整 NT 路径（\??\C:\...）。
pub fn open(
    root: ?HANDLE,
    name: []const u16,
    access: windows.ACCESS_MASK,
    disposition: windows.FILE.CREATE_DISPOSITION,
    options: Opts,
    attrs: windows.FILE.ATTRIBUTE,
) OpenResult {
    if (name.len * 2 > std.math.maxInt(u16)) return .{ .err = .NAME_TOO_LONG };
    var h: HANDLE = undefined;
    var iosb: windows.IO_STATUS_BLOCK = undefined;
    var us = windows.UNICODE_STRING.init(name);
    const oa: windows.OBJECT.ATTRIBUTES = .{ .RootDirectory = root, .ObjectName = &us };
    var acc = access;
    acc.STANDARD.SYNCHRONIZE = true; // 同步 I/O 必须带
    const opts: windows.FILE.MODE = .{
        .DIRECTORY_FILE = options.dir,
        .NON_DIRECTORY_FILE = options.non_dir,
        .OPEN_REPARSE_POINT = options.no_follow,
        .OPEN_FOR_BACKUP_INTENT = options.backup,
        .IO = .SYNCHRONOUS_NONALERT,
    };
    const rc = ntdll.NtCreateFile(&h, acc, &oa, &iosb, null, attrs, .VALID_FLAGS, disposition, opts, null, 0);
    return if (rc == .SUCCESS) .{ .ok = h } else .{ .err = rc };
}

pub fn close(h: HANDLE) void {
    _ = ntdll.NtClose(h);
}

pub const DeleteMode = enum {
    /// FILE_DISPOSITION_POSIX_SEMANTICS：名字立刻从目录里消失（即使别人还开着它），
    /// 父目录马上就是空的，不会出现“目录不为空”需要重试的情况。Windows 10 1607+ 的 NTFS。
    posix,
    /// 传统语义：只是标记“关闭时删除”，最后一个句柄关掉以后名字才消失。
    legacy,
};

/// 把一个以 DELETE 权限打开的句柄标记为删除。POSIX 语义不可用（旧系统、FAT、网络盘）时自动退回传统语义。
/// 和 std/Io/Threaded.zig 的 dirDeleteWindows 同一个降级策略。
pub fn markDelete(h: HANDLE, mode: DeleteMode) NTSTATUS {
    var iosb: windows.IO_STATUS_BLOCK = undefined;
    if (mode == .posix) {
        var info: windows.FILE.DISPOSITION.INFORMATION.EX = .{
            .Flags = .{
                .DELETE = true,
                .POSIX_SEMANTICS = true,
                // 只读文件直接删（Windows 10 1809+），不用先改属性
                .IGNORE_READONLY_ATTRIBUTE = true,
            },
        };
        switch (ntdll.NtSetInformationFile(h, &iosb, &info, @sizeOf(@TypeOf(info)), .DispositionEx)) {
            .INVALID_PARAMETER, .INVALID_INFO_CLASS, .NOT_SUPPORTED => {},
            else => |rc| return rc,
        }
    }
    var legacy: windows.FILE.DISPOSITION.INFORMATION = .{ .DeleteFile = .TRUE };
    return ntdll.NtSetInformationFile(h, &iosb, &legacy, @sizeOf(@TypeOf(legacy)), .Disposition);
}

/// 去掉只读属性（只在旧系统不支持 IGNORE_READONLY_ATTRIBUTE 时用得到）。句柄需要 WRITE_ATTRIBUTES。
pub fn clearReadOnly(h: HANDLE) NTSTATUS {
    var iosb: windows.IO_STATUS_BLOCK = undefined;
    var basic: windows.FILE.BASIC_INFORMATION = undefined;
    const q = ntdll.NtQueryInformationFile(h, &iosb, &basic, @sizeOf(@TypeOf(basic)), .Basic);
    if (q != .SUCCESS) return q;
    basic.FileAttributes.READONLY = false;
    // 时间字段填 0 表示“不修改”（MS 文档 FILE_BASIC_INFORMATION）
    basic.CreationTime = 0;
    basic.LastAccessTime = 0;
    basic.LastWriteTime = 0;
    basic.ChangeTime = 0;
    if (@as(u32, @bitCast(basic.FileAttributes)) == 0) basic.FileAttributes.NORMAL = true;
    return ntdll.NtSetInformationFile(h, &iosb, &basic, @sizeOf(@TypeOf(basic)), .Basic);
}

/// 把以 DELETE 权限打开的 `h` 改名为 `new_name`（相对于目录句柄 `root`，即同目录改名时只给新名字）。
/// 先试 FileRenameInformationEx（POSIX 语义，1709+），不支持就退回传统 FileRenameInformation。
/// `replace` = false 时目标已存在返回 OBJECT_NAME_COLLISION，不会覆盖。
pub fn rename(h: HANDLE, root: ?HANDLE, new_name: []const u16, replace: bool) NTSTATUS {
    const Info = windows.FILE.RENAME_INFORMATION;
    // 结构体按最长路径声明（64 KiB），这里只需要头部 + 名字：用小缓冲区避免爆栈。
    const head = @offsetOf(Info, "FileName");
    var buf: [head + 520]u8 align(@alignOf(Info)) = undefined;
    if (new_name.len * 2 > buf.len - head) return .NAME_TOO_LONG;
    const info: *Info = @ptrCast(&buf);
    info.RootDirectory = root;
    info.FileNameLength = @intCast(new_name.len * 2);
    const dst: [*]u16 = @ptrCast(@alignCast(&buf[head]));
    @memcpy(dst[0..new_name.len], new_name);
    const size: u32 = @intCast(@max(24, head + new_name.len * 2));
    var iosb: windows.IO_STATUS_BLOCK = undefined;
    info.Flags = .{ .REPLACE_IF_EXISTS = replace, .POSIX_SEMANTICS = true, .IGNORE_READONLY_ATTRIBUTE = true };
    switch (ntdll.NtSetInformationFile(h, &iosb, &buf, size, .RenameEx)) {
        .INVALID_PARAMETER, .INVALID_INFO_CLASS, .NOT_SUPPORTED => {},
        else => |rc| return rc,
    }
    info.Flags = .{ .REPLACE_IF_EXISTS = replace };
    return ntdll.NtSetInformationFile(h, &iosb, &buf, size, .Rename);
}

/// 同一目录里改名：用目录句柄做根，只解析一个名字分量。
pub fn renameAt(dir: HANDLE, old: []const u16, new: []const u16) NTSTATUS {
    const h = switch (open(dir, old, .{
        .STANDARD = .{ .RIGHTS = .{ .DELETE = true } },
    }, .OPEN, .{ .no_follow = true, .backup = true }, .{})) {
        .ok => |h| h,
        .err => |e| return e,
    };
    defer close(h);
    return rename(h, dir, new, false);
}

/// 读属性和重解析 tag（FileAttributeTagInformation）。
pub fn attributeTag(h: HANDLE) ?windows.FILE.ATTRIBUTE_TAG_INFO {
    var iosb: windows.IO_STATUS_BLOCK = undefined;
    var info: windows.FILE.ATTRIBUTE_TAG_INFO = undefined;
    const rc = ntdll.NtQueryInformationFile(h, &iosb, &info, @sizeOf(@TypeOf(info)), .AttributeTag);
    return if (rc == .SUCCESS) info else null;
}

/// 在已打开的目录 `dir` 里创建目录联接（junction，挂载点重解析点），指向 `target_nt`（如 \??\C:\x）。
/// 只用于测试“删除时绝不跟随联接”；创建联接不需要管理员权限。
pub fn createJunction(dir: HANDLE, name: []const u16, target_nt: []const u16, print: []const u16) NTSTATUS {
    const h = switch (open(dir, name, .{
        .STANDARD = .{ .RIGHTS = .{ .DELETE = true } },
        .SPECIFIC = .{ .FILE = .{ .WRITE_DATA = true, .WRITE_ATTRIBUTES = true } },
    }, .CREATE, .{ .dir = true, .no_follow = true }, .{})) {
        .ok => |h| h,
        .err => |e| return e,
    };
    defer close(h);

    // REPARSE_DATA_BUFFER（挂载点）：tag、数据长度、保留，接着 4 个 USHORT 偏移/长度，再是两个以 0 结尾的名字。
    var buf: [1024]u8 align(4) = undefined;
    const head = 8;
    const fixed = 8;
    const sub_bytes = target_nt.len * 2;
    const print_bytes = print.len * 2;
    const path_bytes = sub_bytes + 2 + print_bytes + 2;
    if (head + fixed + path_bytes > buf.len) return .NAME_TOO_LONG;
    const w16 = struct {
        fn put(b: []u8, off: usize, v: u16) void {
            std.mem.writeInt(u16, b[off..][0..2], v, .little);
        }
    }.put;
    std.mem.writeInt(u32, buf[0..4], @bitCast(windows.IO_REPARSE_TAG.MOUNT_POINT), .little);
    w16(&buf, 4, @intCast(fixed + path_bytes));
    w16(&buf, 6, 0);
    w16(&buf, 8, 0); // SubstituteNameOffset
    w16(&buf, 10, @intCast(sub_bytes));
    w16(&buf, 12, @intCast(sub_bytes + 2)); // PrintNameOffset
    w16(&buf, 14, @intCast(print_bytes));
    var off: usize = head + fixed;
    for (target_nt) |c| {
        w16(&buf, off, c);
        off += 2;
    }
    w16(&buf, off, 0);
    off += 2;
    for (print) |c| {
        w16(&buf, off, c);
        off += 2;
    }
    w16(&buf, off, 0);
    off += 2;

    var iosb: windows.IO_STATUS_BLOCK = undefined;
    return ntdll.NtFsControlFile(h, null, null, null, &iosb, .SET_REPARSE_POINT, &buf, @intCast(off), null, 0);
}

/// 文件引用号（FileInternalInformation 的 IndexNumber；NTFS 上就是 MFT 的 FRN）。
pub fn fileId(h: HANDLE) ?u64 {
    var iosb: windows.IO_STATUS_BLOCK = undefined;
    var info: windows.FILE.INTERNAL_INFORMATION = undefined;
    const rc = ntdll.NtQueryInformationFile(h, &iosb, &info, @sizeOf(@TypeOf(info)), .Internal);
    return if (rc == .SUCCESS) @bitCast(info.IndexNumber) else null;
}
