//! WSL 注册的发行版。不执行 wsl.exe，也不探测网络路径：显示列表不需要启动虚拟机。
const std = @import("std");
const core = @import("core");
const win32 = @import("win32.zig");

const L = std.unicode.utf8ToUtf16LeStringLiteral;
const registry_path = L("Software\\Microsoft\\Windows\\CurrentVersion\\Lxss");
const modern_root = L("\\\\wsl.localhost");
const legacy_root = L("\\\\wsl$");
pub const shell_id = L("::{B2B4A4D1-2754-4140-A2EB-9A76D9D7CDC6}");
pub const label = L("Linux");

const KEY_ENUMERATE_SUB_KEYS = 0x0008;
const ERROR_MORE_DATA = 234;
extern "advapi32" fn RegEnumKeyExW(win32.HKEY, u32, [*]u16, *u32, ?*u32, ?[*]u16, ?*u32, ?*anyopaque) callconv(.winapi) i32;

pub fn root() []const u16 {
    var v: std.os.windows.RTL_OSVERSIONINFOW = undefined;
    v.dwOSVersionInfoSize = @sizeOf(std.os.windows.RTL_OSVERSIONINFOW);
    if (std.os.windows.ntdll.RtlGetVersion(&v) == .SUCCESS and v.dwBuildNumber >= 22000) return modern_root;
    return legacy_root;
}

pub fn isRoot(p: []const u16) bool {
    if (std.mem.eql(u16, p, shell_id)) return true;
    const end = core.path.server(p) orelse return false;
    const host = p[2..end];
    return asciiEqual(host, "wsl.localhost") or asciiEqual(host, "wsl$");
}

fn asciiEqual(p: []const u16, expected: []const u8) bool {
    if (p.len != expected.len) return false;
    for (p, expected) |a, b| {
        if (a > 127 or std.ascii.toLower(@intCast(a)) != b) return false;
    }
    return true;
}

fn validName(name: []const u16) bool {
    return name.len > 0 and !std.mem.eql(u16, name, L(".")) and !std.mem.eql(u16, name, L("..")) and
        std.mem.indexOfAny(u16, name, &.{ '\\', '/', 0 }) == null;
}

pub const Reader = struct {
    key: win32.HKEY,
    index: u32 = 0,

    pub fn open() ?Reader {
        var key: ?win32.HKEY = null;
        if (win32.RegOpenKeyExW(win32.HKEY_CURRENT_USER, registry_path, 0, KEY_ENUMERATE_SUB_KEYS, &key) != 0) return null;
        return .{ .key = key orelse return null };
    }

    pub fn close(r: Reader) void {
        _ = win32.RegCloseKey(r.key);
    }

    /// 返回一个已注册的发行版名，切片借用调用方缓冲区。
    pub fn next(r: *Reader, name: *[256]u16) ?[]const u16 {
        while (true) {
            var key_name: [256]u16 = undefined;
            var n: u32 = key_name.len;
            const rc = RegEnumKeyExW(r.key, r.index, &key_name, &n, null, null, null, null);
            r.index += 1;
            if (rc == ERROR_MORE_DATA) continue;
            if (rc != 0) return null;
            // WSL 的发行版子键为 {GUID}，不把 Lxss 的其他配置子键当发行版。
            if (n != 38 or key_name[0] != '{' or key_name[n - 1] != '}') continue;
            key_name[n] = 0;
            var bytes: u32 = @sizeOf([256]u16);
            if (win32.RegGetValueW(r.key, key_name[0..n :0], L("DistributionName"), win32.RRF_RT_REG_SZ, null, name, &bytes) != 0) continue;
            if (bytes < 2 or bytes % 2 != 0 or bytes > @sizeOf([256]u16)) continue;
            const s = name[0 .. bytes / 2 - 1];
            if (validName(s)) return s;
        }
    }
};

pub fn available() bool {
    var r = Reader.open() orelse return false;
    defer r.close();
    var name: [256]u16 = undefined;
    return r.next(&name) != null;
}

test "WSL source aliases match only the namespace root" {
    try std.testing.expect(isRoot(L("\\\\wsl$")));
    try std.testing.expect(isRoot(L("//WSL.LOCALHOST/")));
    try std.testing.expect(!isRoot(label)); // 不抢占名为 Linux 的相对文件夹。
    try std.testing.expect(isRoot(shell_id));
    try std.testing.expect(!isRoot(L("\\\\wsl.localhost\\Ubuntu")));
    try std.testing.expect(!isRoot(L("\\\\wsl.localhost.example")));
    try std.testing.expect(!isRoot(L("\\\\server")));
    try std.testing.expect(validName(L("Ubuntu-24.04")));
    try std.testing.expect(!validName(L("bad\\path")));
}
