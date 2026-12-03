//! 文件操作历史以卷和文件 ID 识别项目，不把同路径的新项目当成旧项目。
//! 只打开文件本身（包括重解析点），不读文件内容。无法取得 ID 时调用方应拒绝自动操作。
//! 身份核对不能识别原文件的内容被修改，也不是目录子项快照；路径式操作在检查后仍有竞争窗口。

const std = @import("std");
const core = @import("core");
const win32 = @import("win32.zig");
const nt = @import("nt.zig");
const windows = std.os.windows;

extern "kernel32" fn GetFileInformationByHandleEx(windows.HANDLE, u32, *anyopaque, u32) callconv(.winapi) win32.BOOL;

pub const Identity = extern struct {
    volume: u64,
    file: [16]u8,

    pub fn fromHandle(h: windows.HANDLE) ?Identity {
        var info: Identity = undefined;
        if (!GetFileInformationByHandleEx(h, 18, &info, @sizeOf(Identity)).toBool()) return null; // FileIdInfo
        if (std.mem.allEqual(u8, &info.file, 0)) return null;
        return info;
    }

    pub fn at(path: []const u16) ?Identity {
        var buf: [core.path.max_len + 8]u16 = undefined;
        const native = core.path.toNt(&buf, path) catch return null;
        const h = switch (nt.open(null, native, .{ .SPECIFIC = .{ .FILE = .{ .READ_ATTRIBUTES = true } } }, .OPEN, .{ .no_follow = true, .backup = true }, .{})) {
            .ok => |got| got,
            .err => return null,
        };
        defer nt.close(h);
        return fromHandle(h);
    }

    pub fn matches(expected: ?Identity, path: []const u16) bool {
        const want = expected orelse return false;
        const now = at(path) orelse return false;
        return want.volume == now.volume and std.mem.eql(u8, &want.file, &now.file);
    }

    pub fn matchesHandle(expected: ?Identity, h: windows.HANDLE) bool {
        const want = expected orelse return false;
        const now = fromHandle(h) orelse return false;
        return want.volume == now.volume and std.mem.eql(u8, &want.file, &now.file);
    }
};
