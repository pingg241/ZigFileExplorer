//! 设置：显示隐藏的项目、显示受保护的操作系统文件、显示文件扩展名、主题。
//!
//! 前三项（还有“项目复选框”“用彩色显示加密或压缩的 NTFS 文件”）和资源管理器共用同一份设置（SHGetSetSettings 读写 SHELLSTATE），在 zfe 里改了资源管理器
//! 也跟着变，反过来也一样（收到 WM_SETTINGCHANGE 时重读）——换掉资源管理器的人不需要再设一遍。
//! 文档：
//!   https://learn.microsoft.com/windows/win32/api/shlobj_core/nf-shlobj_core-shgetsetsettings
//!   https://learn.microsoft.com/windows/win32/api/shlobj_core/ns-shlobj_core-shellstatea
//!   （fShowAllObjects：“TRUE to show all objects, including hidden files and folders”；
//!     fShowExtensions：显示扩展名；fShowSuperHidden：“TRUE to show operating system files”）
//!
//! 扩展名和资源管理器一样只对“已知类型”隐藏：HKCR 下有 `.ext` 这个键才算已知；
//! 它的 ProgID 下有 NeverShowExt 的（快捷方式 .lnk、.url）总是隐藏，有 AlwaysShowExt 的总是显示。
//! 每种扩展名查一次注册表后缓存。
//!
//! 主题（跟随系统 / 浅色 / 深色）是 zfe 自己的设置，存在 HKCU\Software\zfe 的 Theme（DWORD 0/1/2）。

const std = @import("std");
const core = @import("core");
const win32 = @import("../platform/win/win32.zig");

const L = std.unicode.utf8ToUtf16LeStringLiteral;

// ---------------------------------------------------------------- shlobj_core.h

/// SHELLSTATEW：开头一个 DWORD 位域（17 位），中间 6 个 32 位字段，最后又一个位域。共 32 字节。
const SHELLSTATEW = extern struct {
    flags: u32 = 0,
    win95_unused: u32 = 0,
    win95_unused2: u32 = 0,
    lparam_sort: i32 = 0,
    sort_direction: i32 = 0,
    version: u32 = 0,
    not_used: u32 = 0,
    flags2: u32 = 0,
};
comptime {
    std.debug.assert(@sizeOf(SHELLSTATEW) == 32);
}
// 位域顺序（shlobj.h）：fShowAllObjects 第 0 位，fShowExtensions 第 1 位，…，fShowSuperHidden 第 15 位
const bit_all_objects: u32 = 1 << 0;
const bit_extensions: u32 = 1 << 1;
const bit_comp_color: u32 = 1 << 4; // fShowCompColor
const bit_info_tip: u32 = 1 << 11; // fShowInfoTip
const bit_super_hidden: u32 = 1 << 15;
// 第二个位域：fSepProcess、fStartPanelOn、fShowStartPage 之后第 3 位是 fAutoCheckSelect
const bit2_auto_check_select: u32 = 1 << 3;
const SSF_SHOWALLOBJECTS: u32 = 0x00000001;
const SSF_SHOWEXTENSIONS: u32 = 0x00000002;
const SSF_SHOWCOMPCOLOR: u32 = 0x00000008;
const SSF_SHOWINFOTIP: u32 = 0x00002000;
const SSF_SHOWSUPERHIDDEN: u32 = 0x00040000;
const SSF_AUTOCHECKSELECT: u32 = 0x00800000;

extern "shell32" fn SHGetSetSettings(*SHELLSTATEW, u32, i32) callconv(.winapi) void;

pub const Shell = struct {
    show_hidden: bool = true,
    show_protected: bool = true,
    show_ext: bool = true,
    /// “项目复选框”（fAutoCheckSelect）
    check_boxes: bool = false,
    /// “用彩色显示加密或压缩的 NTFS 文件”（fShowCompColor）
    comp_color: bool = false,
    /// “为文件夹和桌面项显示提示信息”（fShowInfoTip）
    info_tip: bool = true,
    /// 导航窗格“展开到打开的文件夹”：HKCU\…\Explorer\Advanced 的 NavPaneExpandToCurrentFolder（DWORD，默认 0）。
    /// 不在 SHELLSTATE 里，资源管理器在“文件夹选项 → 查看 → 导航窗格”里改的就是这个值。
    nav_expand: bool = false,
    /// 导航窗格“显示所有文件夹”：同一个键下的 NavPaneShowAllFolders（DWORD，默认 0）。
    /// 打开后多出用户文件夹、控制面板，文件夹树里也列隐藏文件夹（按“隐藏的项目”设置）。
    nav_all: bool = false,

    pub fn visibility(s: Shell) core.entries.Visibility {
        return .{ .hide_hidden = !s.show_hidden, .hide_protected = !s.show_protected };
    }
};

pub fn readShell() Shell {
    var ss: SHELLSTATEW = .{};
    SHGetSetSettings(&ss, SSF_SHOWALLOBJECTS | SSF_SHOWEXTENSIONS | SSF_SHOWSUPERHIDDEN | SSF_AUTOCHECKSELECT | SSF_SHOWCOMPCOLOR | SSF_SHOWINFOTIP, 0);
    return .{
        .show_hidden = ss.flags & bit_all_objects != 0,
        .show_protected = ss.flags & bit_super_hidden != 0,
        .show_ext = ss.flags & bit_extensions != 0,
        .check_boxes = ss.flags2 & bit2_auto_check_select != 0,
        .comp_color = ss.flags & bit_comp_color != 0,
        .info_tip = ss.flags & bit_info_tip != 0,
        .nav_expand = (win32.readUserDword(adv_key, L("NavPaneExpandToCurrentFolder")) orelse 0) != 0,
        .nav_all = (win32.readUserDword(adv_key, L("NavPaneShowAllFolders")) orelse 0) != 0,
    };
}

const adv_key = L("Software\\Microsoft\\Windows\\CurrentVersion\\Explorer\\Advanced");

/// 改“展开到打开的文件夹”（和资源管理器同一个值）。
pub fn writeNavExpand(on: bool) void {
    const v: u32 = @intFromBool(on);
    _ = win32.RegSetKeyValueW(win32.HKEY_CURRENT_USER, adv_key, L("NavPaneExpandToCurrentFolder"), win32.REG_DWORD, &v, @sizeOf(u32));
}

/// 改“显示所有文件夹”（和资源管理器同一个值）。
pub fn writeNavAll(on: bool) void {
    const v: u32 = @intFromBool(on);
    _ = win32.RegSetKeyValueW(win32.HKEY_CURRENT_USER, adv_key, L("NavPaneShowAllFolders"), win32.REG_DWORD, &v, @sizeOf(u32));
}

pub const Which = enum { hidden, protected, ext, check_boxes, comp_color };

/// 改一项（同时改了资源管理器的这项设置）。
pub fn writeShell(which: Which, on: bool) void {
    var ss: SHELLSTATEW = .{};
    if (which == .check_boxes) {
        if (on) ss.flags2 |= bit2_auto_check_select;
        return SHGetSetSettings(&ss, SSF_AUTOCHECKSELECT, 1);
    }
    const mask, const bit = switch (which) {
        .hidden => .{ SSF_SHOWALLOBJECTS, bit_all_objects },
        .protected => .{ SSF_SHOWSUPERHIDDEN, bit_super_hidden },
        .ext => .{ SSF_SHOWEXTENSIONS, bit_extensions },
        .comp_color => .{ SSF_SHOWCOMPCOLOR, bit_comp_color },
        .check_boxes => unreachable,
    };
    if (on) ss.flags |= bit;
    SHGetSetSettings(&ss, mask, 1);
}

// ---------------------------------------------------------------- 主题

pub const ThemeMode = enum(u32) { system = 0, light = 1, dark = 2 };

const zfe_key = L("Software\\zfe");

pub fn readTheme() ThemeMode {
    const v = win32.readUserDword(zfe_key, L("Theme")) orelse return .system;
    return std.enums.fromInt(ThemeMode, v) orelse .system;
}

pub fn writeTheme(m: ThemeMode) void {
    const v: u32 = @backingInt(m);
    // RegSetKeyValueW：子键不存在时会创建（文档原文 “If the subkey does not exist, it is created”）
    _ = win32.RegSetKeyValueW(win32.HKEY_CURRENT_USER, zfe_key, L("Theme"), win32.REG_DWORD, &v, @sizeOf(u32));
}

// ---------------------------------------------------------------- 文件夹大小

/// “大小”列显示文件夹大小（默认开）。
pub fn readFolderSizes() bool {
    return (win32.readUserDword(zfe_key, L("FolderSizes")) orelse 1) != 0;
}

pub fn writeFolderSizes(on: bool) void {
    const v: u32 = @intFromBool(on);
    _ = win32.RegSetKeyValueW(win32.HKEY_CURRENT_USER, zfe_key, L("FolderSizes"), win32.REG_DWORD, &v, @sizeOf(u32));
}

// ---------------------------------------------------------------- 扩展名

pub const ExtKind = enum(u8) { unknown_type, known, never_show, always_show };

/// 一个扩展名在注册表里的登记：显不显示扩展名，是不是快捷方式类型（ProgID 下有 IsShortcut 值，
/// 例如 lnkfile；这类文件的图标叠一个快捷方式箭头）。
pub const ExtInfo = struct { kind: ExtKind, shortcut: bool = false };

pub const ExtCache = struct {
    map: std.HashMapUnmanaged([]const u16, ExtInfo, Ctx, 80) = .empty,
    arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator),

    pub fn deinit(c: *ExtCache) void {
        c.map.deinit(c.arena.child_allocator);
        c.arena.deinit();
    }

    pub fn kind(c: *ExtCache, ext: []const u16) ExtKind {
        return c.info(ext).kind;
    }

    /// 文件名 `name` 的类型是不是快捷方式。
    pub fn isShortcut(c: *ExtCache, name: []const u16) bool {
        const ext = core.entries.extension(name);
        return ext.len > 0 and c.info(ext).shortcut;
    }

    pub fn info(c: *ExtCache, ext: []const u16) ExtInfo {
        if (ext.len == 0 or ext.len > 40) return .{ .kind = .unknown_type };
        var low: [40]u16 = undefined;
        for (ext, low[0..ext.len]) |ch, *o| o.* = if (ch >= 'A' and ch <= 'Z') ch + 32 else ch;
        const key = low[0..ext.len];
        if (c.map.get(key)) |k| return k;
        const k = lookup(key);
        const dup = c.arena.allocator().dupe(u16, key) catch return k;
        c.map.put(c.arena.child_allocator, dup, k) catch {};
        return k;
    }

    pub fn clear(c: *ExtCache) void {
        c.map.clearRetainingCapacity();
        _ = c.arena.reset(.retain_capacity);
    }
};

const Ctx = struct {
    pub fn hash(_: Ctx, k: []const u16) u64 {
        return std.hash.Wyhash.hash(0, std.mem.sliceAsBytes(k));
    }
    pub fn eql(_: Ctx, a: []const u16, b: []const u16) bool {
        return std.mem.eql(u16, a, b);
    }
};

fn lookup(ext: []const u16) ExtInfo {
    var name: [48:0]u16 = undefined;
    name[0] = '.';
    @memcpy(name[1..][0..ext.len], ext);
    name[1 + ext.len] = 0;
    const dot = name[0 .. 1 + ext.len :0];
    var hk: ?win32.HKEY = null;
    if (win32.RegOpenKeyExW(win32.HKEY_CLASSES_ROOT, dot, 0, win32.KEY_QUERY_VALUE, &hk) != 0) return .{ .kind = .unknown_type };
    defer _ = win32.RegCloseKey(hk.?);
    var prog: [260]u16 = undefined;
    var cb: u32 = @sizeOf(@TypeOf(prog));
    if (win32.RegGetValueW(hk.?, null, null, win32.RRF_RT_REG_SZ, null, &prog, &cb) != 0 or cb < 4) return .{ .kind = .known };
    const pz: [*:0]const u16 = @ptrCast(&prog);
    const shortcut = win32.RegGetValueW(win32.HKEY_CLASSES_ROOT, pz, L("IsShortcut"), win32.RRF_RT_ANY, null, null, null) == 0;
    if (win32.RegGetValueW(win32.HKEY_CLASSES_ROOT, pz, L("NeverShowExt"), win32.RRF_RT_ANY, null, null, null) == 0) return .{ .kind = .never_show, .shortcut = shortcut };
    if (win32.RegGetValueW(win32.HKEY_CLASSES_ROOT, pz, L("AlwaysShowExt"), win32.RRF_RT_ANY, null, null, null) == 0) return .{ .kind = .always_show, .shortcut = shortcut };
    return .{ .kind = .known, .shortcut = shortcut };
}

/// 要显示的名字：按设置去掉扩展名（文件夹、没有扩展名的不动）。
pub fn displayName(c: *ExtCache, show_ext: bool, name: []const u16, is_dir: bool) []const u16 {
    if (is_dir) return name;
    const ext = core.entries.extension(name);
    if (ext.len == 0) return name;
    const strip = switch (c.kind(ext)) {
        .unknown_type, .always_show => false,
        .never_show => true,
        .known => !show_ext,
    };
    return if (strip) name[0 .. name.len - ext.len - 1] else name;
}
