//! 把 zfe 设为默认文件管理器：Win+E、双击桌面上的文件夹、别的程序用 ShellExecute 打开文件夹或驱动器时开 zfe。
//!
//! 只写当前用户的 HKCU\Software\Classes（不要管理员，不动 HKLM），恢复时只删自己写的东西：
//!   * Win+E：HKCU\Software\Classes\CLSID\{52205fd8-5dfb-447d-801a-d0b52f2e83e1}\shell\opennewwindow\command
//!     默认值 = "zfe.exe"，DelegateExecute = ""（空值盖住 HKLM 里同名的 DelegateExecute，
//!     不然 Shell 还是走资源管理器的 COM 处理程序）。FileVoyager、Files 都是这样接管 Win+E 的。
//!   * 打开文件夹 / 驱动器：Directory\shell 和 Drive\shell 加一个动词 zfe.open（command = "zfe.exe" "%1"），
//!     并把它设成这两类的默认动词（shell 键的默认值）。不改 Folder\shell\open：Folder 还包括控制面板这类
//!     虚拟文件夹，Files 改 Folder\shell\open 以后双击桌面文件夹没反应（files-community/Files#16251）。
//! 改完发 SHChangeNotify(SHCNE_ASSOCCHANGED) 让 Shell 重新读关联。
//! "%1" 是驱动器时是 "C:\"，命令行解析会把 \" 当成转义的引号，main.zig 的 startPath 会把它还原。

const std = @import("std");
const win32 = @import("win32.zig");

const L = std.unicode.utf8ToUtf16LeStringLiteral;

extern "advapi32" fn RegDeleteTreeW(win32.HKEY, ?[*:0]const u16) callconv(.winapi) i32;
extern "advapi32" fn RegDeleteKeyValueW(win32.HKEY, ?[*:0]const u16, ?[*:0]const u16) callconv(.winapi) i32;
extern "shell32" fn SHChangeNotify(i32, u32, ?*const anyopaque, ?*const anyopaque) callconv(.winapi) void;

const REG_SZ = 1;
const SHCNE_ASSOCCHANGED = 0x08000000;
const SHCNF_IDLIST = 0;

const win_e_key = L("Software\\Classes\\CLSID\\{52205fd8-5dfb-447d-801a-d0b52f2e83e1}");
const win_e_cmd = L("Software\\Classes\\CLSID\\{52205fd8-5dfb-447d-801a-d0b52f2e83e1}\\shell\\opennewwindow\\command");
const verb = L("zfe.open");
const classes = [_][:0]const u16{ L("Software\\Classes\\Directory\\shell"), L("Software\\Classes\\Drive\\shell") };
const verb_keys = [_][:0]const u16{ L("Software\\Classes\\Directory\\shell\\zfe.open"), L("Software\\Classes\\Drive\\shell\\zfe.open") };
const verb_cmds = [_][:0]const u16{ L("Software\\Classes\\Directory\\shell\\zfe.open\\command"), L("Software\\Classes\\Drive\\shell\\zfe.open\\command") };

fn setStr(subkey: [*:0]const u16, name: ?[*:0]const u16, value: []const u16) bool {
    const bytes: u32 = @intCast((value.len + 1) * 2);
    return win32.RegSetKeyValueW(win32.HKEY_CURRENT_USER, subkey, name, REG_SZ, value.ptr, bytes) == 0;
}

/// 读一个字符串值（不存在返回 null）。
fn getStr(subkey: [*:0]const u16, name: ?[*:0]const u16, buf: []u16) ?[]const u16 {
    var cb: u32 = @intCast(buf.len * 2);
    if (win32.RegGetValueW(win32.HKEY_CURRENT_USER, subkey, name, win32.RRF_RT_REG_SZ, null, buf.ptr, &cb) != 0) return null;
    const n = cb / 2;
    return buf[0..if (n > 0 and buf[n - 1] == 0) n - 1 else n];
}

/// 本程序的完整路径加引号："C:\…\zfe.exe"。
fn exeQuoted(buf: []u16) ?[]u16 {
    const n = win32.GetModuleFileNameW(null, buf[1..].ptr, @intCast(buf.len - 3));
    if (n == 0 or n >= buf.len - 3) return null;
    buf[0] = '"';
    buf[n + 1] = '"';
    return buf[0 .. n + 2];
}

pub const State = enum { off, on, other_copy };

/// 现在是不是：on = Win+E 指向的就是这个 zfe.exe；other_copy = 指向别处的 zfe（比如换了位置以后）。
pub fn state() State {
    var b1: [1024]u16 = undefined;
    var b2: [1024]u16 = undefined;
    const cur = getStr(win_e_cmd, null, &b1) orelse return .off;
    const me = exeQuoted(&b2) orelse return .off;
    if (eqlFold(cur, me)) return .on;
    var b3: [64]u16 = undefined;
    const dflt = getStr(classes[0], null, &b3) orelse return .off;
    return if (std.mem.eql(u16, dflt, verb)) .other_copy else .off;
}

pub const Error = error{ RegistryWriteFailed, ExePathTooLong };

/// 接管 Win+E 和打开文件夹 / 驱动器。
pub fn enable() Error!void {
    var b: [1024]u16 = undefined;
    const exe = exeQuoted(&b) orelse return error.ExePathTooLong;
    var cmd_buf: [1100]u16 = undefined;
    @memcpy(cmd_buf[0..exe.len], exe);
    const tail = L(" \"%1\"");
    @memcpy(cmd_buf[exe.len..][0..tail.len], tail);
    const cmd = cmd_buf[0 .. exe.len + tail.len];

    if (!setStr(win_e_cmd, null, exe)) return error.RegistryWriteFailed;
    if (!setStr(win_e_cmd, L("DelegateExecute"), L(""))) return error.RegistryWriteFailed;
    for (classes, verb_keys, verb_cmds) |cls, key, c| {
        if (!setStr(key, null, L("用 zfe 打开"))) return error.RegistryWriteFailed;
        if (!setStr(c, null, cmd)) return error.RegistryWriteFailed;
        if (!setStr(cls, null, verb)) return error.RegistryWriteFailed;
    }
    SHChangeNotify(SHCNE_ASSOCCHANGED, SHCNF_IDLIST, null, null);
}

/// 恢复资源管理器：只删 zfe 自己写的键和值（默认动词只在还是 zfe.open 时才删）。
pub fn disable() void {
    var b: [1024]u16 = undefined;
    // Win+E 的键只在指向某个 zfe 时删（用户可能另装了别的文件管理器）
    if (getStr(win_e_cmd, null, &b)) |cur| {
        if (endsWithZfe(cur)) _ = RegDeleteTreeW(win32.HKEY_CURRENT_USER, win_e_key);
    }
    for (classes, verb_keys) |cls, key| {
        var d: [64]u16 = undefined;
        if (getStr(cls, null, &d)) |v| if (std.mem.eql(u16, v, verb)) {
            _ = RegDeleteKeyValueW(win32.HKEY_CURRENT_USER, cls, null);
        };
        _ = RegDeleteTreeW(win32.HKEY_CURRENT_USER, key);
    }
    SHChangeNotify(SHCNE_ASSOCCHANGED, SHCNF_IDLIST, null, null);
}

fn lower(c: u16) u16 {
    return if (c >= 'A' and c <= 'Z') c + 32 else c;
}

fn eqlFold(a: []const u16, b: []const u16) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| if (lower(x) != lower(y)) return false;
    return true;
}

fn endsWithZfe(cmd: []const u16) bool {
    var s = cmd;
    while (s.len > 0 and (s[s.len - 1] == '"' or s[s.len - 1] == ' ')) s = s[0 .. s.len - 1];
    const tail = L("zfe.exe");
    if (s.len < tail.len) return false;
    return eqlFold(s[s.len - tail.len ..], tail);
}

test endsWithZfe {
    try std.testing.expect(endsWithZfe(L("\"C:\\Tools\\ZFE.EXE\"")));
    try std.testing.expect(!endsWithZfe(L("\"C:\\FileVoyager\\FileVoyager.exe\"")));
}
