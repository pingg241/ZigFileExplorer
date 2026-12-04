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
//! 主题（跟随系统 / 浅色 / 深色 / 纯黑 / 暖色）是 zfe 自己的设置，存在 HKCU\Software\zfe 的 Theme（DWORD 0~4）；
//! 强调色跟不跟随系统存在 SystemAccent。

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
// 位域顺序（shlobj.h）：fShowAllObjects 0, fShowExtensions 1, fNoConfirmRecycle 2, fShowSysFiles 3,
// fShowCompColor 4, fDoubleClickInWebView 5, …, fShowInfoTip 11, …, fShowSuperHidden 15
const bit_all_objects: u32 = 1 << 0;
const bit_extensions: u32 = 1 << 1;
const bit_no_confirm_recycle: u32 = 1 << 2;
const bit_comp_color: u32 = 1 << 4; // fShowCompColor
const bit_double_click: u32 = 1 << 5; // fDoubleClickInWebView：TRUE 双击打开，FALSE 单击打开
const bit_info_tip: u32 = 1 << 11; // fShowInfoTip
const bit_super_hidden: u32 = 1 << 15;
// 第二个位域：fSepProcess 0, fStartPanelOn 1, fShowStartPage 2, fAutoCheckSelect 3, fIconsOnly 4,
// fShowTypeOverlay 5, fShowStatusBar 6
const bit2_auto_check_select: u32 = 1 << 3;
const bit2_icons_only: u32 = 1 << 4;
const bit2_status_bar: u32 = 1 << 6;
const SSF_SHOWALLOBJECTS: u32 = 0x00000001;
const SSF_SHOWEXTENSIONS: u32 = 0x00000002;
const SSF_SHOWCOMPCOLOR: u32 = 0x00000008;
const SSF_DOUBLECLICKINWEBVIEW: u32 = 0x00000080;
const SSF_SHOWINFOTIP: u32 = 0x00002000;
const SSF_NOCONFIRMRECYCLE: u32 = 0x00008000;
const SSF_SHOWSUPERHIDDEN: u32 = 0x00040000;
const SSF_AUTOCHECKSELECT: u32 = 0x00800000;
const SSF_ICONSONLY: u32 = 0x01000000;
const SSF_SHOWSTATUSBAR: u32 = 0x04000000;

extern "shell32" fn SHGetSetSettings(*SHELLSTATEW, u32, i32) callconv(.winapi) void;

/// CABINETSTATE（shlobj.h）：两个 WORD，然后一个 32 位位域（fFullPathTitle 第 0 位 … fNewWindowMode 第 5 位），
/// 最后 fMenuEnumFilter。ReadCabinetState / WriteCabinetState 读写，资源管理器“文件夹选项”改的就是它。
/// https://learn.microsoft.com/windows/win32/api/shlobj_core/ns-shlobj_core-cabinetstate
const CABINETSTATE = extern struct {
    cLength: u16 = @sizeOf(CABINETSTATE),
    nVersion: u16 = 2, // CABINETSTATE_VERSION
    flags: u32 = 0,
    fMenuEnumFilter: u32 = 0,
};
comptime {
    std.debug.assert(@sizeOf(CABINETSTATE) == 12);
}
const cab_full_path: u32 = 1 << 0; // fFullPathTitle
const cab_new_window: u32 = 1 << 5; // fNewWindowMode
extern "shell32" fn ReadCabinetState(*CABINETSTATE, c_int) callconv(.winapi) win32.BOOL;
extern "shell32" fn WriteCabinetState(*CABINETSTATE) callconv(.winapi) win32.BOOL;

fn readCabinet() CABINETSTATE {
    var cs: CABINETSTATE = .{};
    _ = ReadCabinetState(&cs, @sizeOf(CABINETSTATE));
    return cs;
}

/// “打开文件资源管理器时打开”：Explorer\Advanced 的 LaunchTo（DWORD）。
/// 2 = 主文件夹（快速访问，默认），1 = 此电脑，3 = 下载，4 = OneDrive（Windows 11 22593 起）。
pub const LaunchTo = enum(u32) { this_pc = 1, home = 2, downloads = 3, onedrive = 4 };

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
    /// “通过单击打开项目（指向时选定）”：fDoubleClickInWebView 为假
    single_click: bool = false,
    /// “在不同窗口中打开不同的文件夹”（CABINETSTATE.fNewWindowMode）
    new_window: bool = false,
    /// “在标题栏中显示完整路径”（CABINETSTATE.fFullPathTitle）
    full_path: bool = true,
    /// “始终显示图标，从不显示缩略图”（fIconsOnly）
    icons_only: bool = false,
    /// “显示状态栏”（fShowStatusBar）
    status_bar: bool = true,
    /// 移到回收站前确认（回收站属性里的“显示删除确认对话框”，fNoConfirmRecycle 为假）
    confirm_delete: bool = false,
    /// “隐藏空的驱动器”：Advanced\HideDrivesWithNoMedia（读卡器没插卡这类；资源管理器默认隐藏）
    hide_empty_drives: bool = true,
    /// “在预览窗格中显示预览处理程序”：Advanced\ShowPreviewHandlers（默认 1）
    preview_handlers: bool = true,
    /// 隐私：“显示最近使用的文件”：Explorer\ShowRecent（默认 1）
    show_recent: bool = true,
    /// 隐私：“显示常用文件夹”：Explorer\ShowFrequent（默认 1）
    show_frequent: bool = true,
    launch_to: LaunchTo = .home,

    pub fn visibility(s: Shell) core.entries.Visibility {
        return .{ .hide_hidden = !s.show_hidden, .hide_protected = !s.show_protected };
    }
};

/// 资源管理器装好时的样子（“还原为默认值”）：隐藏的项目、扩展名、受保护的系统文件都不显示，
/// 双击打开、同一窗口、标题栏不显示完整路径、显示状态栏和提示信息、隐藏空驱动器、隐私两项都显示、启动到主文件夹。
pub const defaults: Shell = .{
    .show_hidden = false,
    .show_protected = false,
    .show_ext = false,
    .check_boxes = false,
    .comp_color = false,
    .info_tip = true,
    .nav_expand = false,
    .nav_all = false,
    .single_click = false,
    .new_window = false,
    .full_path = false,
    .icons_only = false,
    .status_bar = true,
    .confirm_delete = false,
    .hide_empty_drives = true,
    .preview_handlers = true,
    .show_recent = true,
    .show_frequent = true,
    .launch_to = .home,
};

const all_ssf = SSF_SHOWALLOBJECTS | SSF_SHOWEXTENSIONS | SSF_SHOWSUPERHIDDEN | SSF_AUTOCHECKSELECT | SSF_SHOWCOMPCOLOR | SSF_SHOWINFOTIP |
    SSF_DOUBLECLICKINWEBVIEW | SSF_ICONSONLY | SSF_SHOWSTATUSBAR | SSF_NOCONFIRMRECYCLE;

pub fn readShell() Shell {
    var ss: SHELLSTATEW = .{};
    SHGetSetSettings(&ss, all_ssf, 0);
    const cs = readCabinet();
    const lt = win32.readUserDword(adv_key, L("LaunchTo")) orelse 2;
    return .{
        .show_hidden = ss.flags & bit_all_objects != 0,
        .show_protected = ss.flags & bit_super_hidden != 0,
        .show_ext = ss.flags & bit_extensions != 0,
        .check_boxes = ss.flags2 & bit2_auto_check_select != 0,
        .comp_color = ss.flags & bit_comp_color != 0,
        .info_tip = ss.flags & bit_info_tip != 0,
        .single_click = ss.flags & bit_double_click == 0,
        .icons_only = ss.flags2 & bit2_icons_only != 0,
        .status_bar = ss.flags2 & bit2_status_bar != 0,
        .confirm_delete = ss.flags & bit_no_confirm_recycle == 0,
        .new_window = cs.flags & cab_new_window != 0,
        .full_path = cs.flags & cab_full_path != 0,
        .nav_expand = (win32.readUserDword(adv_key, L("NavPaneExpandToCurrentFolder")) orelse 0) != 0,
        .nav_all = (win32.readUserDword(adv_key, L("NavPaneShowAllFolders")) orelse 0) != 0,
        .hide_empty_drives = (win32.readUserDword(adv_key, L("HideDrivesWithNoMedia")) orelse 1) != 0,
        .preview_handlers = (win32.readUserDword(adv_key, L("ShowPreviewHandlers")) orelse 1) != 0,
        .show_recent = (win32.readUserDword(explorer_key, L("ShowRecent")) orelse 1) != 0,
        .show_frequent = (win32.readUserDword(explorer_key, L("ShowFrequent")) orelse 1) != 0,
        .launch_to = std.enums.fromInt(LaunchTo, lt) orelse .home,
    };
}

const adv_key = L("Software\\Microsoft\\Windows\\CurrentVersion\\Explorer\\Advanced");
const explorer_key = L("Software\\Microsoft\\Windows\\CurrentVersion\\Explorer");

fn writeDword(key: [*:0]const u16, name: [*:0]const u16, v: u32) void {
    _ = win32.RegSetKeyValueW(win32.HKEY_CURRENT_USER, key, name, win32.REG_DWORD, &v, @sizeOf(u32));
}

/// 改“展开到打开的文件夹”（和资源管理器同一个值）。
pub fn writeNavExpand(on: bool) void {
    writeDword(adv_key, L("NavPaneExpandToCurrentFolder"), @intFromBool(on));
}

/// 改“显示所有文件夹”（和资源管理器同一个值）。
pub fn writeNavAll(on: bool) void {
    writeDword(adv_key, L("NavPaneShowAllFolders"), @intFromBool(on));
}

pub fn writeLaunchTo(v: LaunchTo) void {
    writeDword(adv_key, L("LaunchTo"), @backingInt(v));
}

pub const Which = enum {
    hidden,
    protected,
    ext,
    check_boxes,
    comp_color,
    info_tip,
    single_click,
    icons_only,
    status_bar,
    confirm_delete,
    new_window,
    full_path,
    nav_expand,
    nav_all,
    hide_empty_drives,
    preview_handlers,
    show_recent,
    show_frequent,
};

pub fn get(s: Shell, which: Which) bool {
    return switch (which) {
        .hidden => s.show_hidden,
        .protected => s.show_protected,
        .ext => s.show_ext,
        inline else => |w| @field(s, @tagName(w)),
    };
}

/// 改一项（同时改了资源管理器的这项设置）。
pub fn writeShell(which: Which, on: bool) void {
    switch (which) {
        .nav_expand => return writeNavExpand(on),
        .nav_all => return writeNavAll(on),
        .hide_empty_drives => return writeDword(adv_key, L("HideDrivesWithNoMedia"), @intFromBool(on)),
        .preview_handlers => return writeDword(adv_key, L("ShowPreviewHandlers"), @intFromBool(on)),
        .show_recent => return writeDword(explorer_key, L("ShowRecent"), @intFromBool(on)),
        .show_frequent => return writeDword(explorer_key, L("ShowFrequent"), @intFromBool(on)),
        .new_window, .full_path => {
            var cs = readCabinet();
            const bit = if (which == .new_window) cab_new_window else cab_full_path;
            if (on) cs.flags |= bit else cs.flags &= ~bit;
            cs.cLength = @sizeOf(CABINETSTATE);
            _ = WriteCabinetState(&cs);
            return;
        },
        else => {},
    }
    var ss: SHELLSTATEW = .{};
    // 第二个位域里的
    const second: ?struct { u32, u32 } = switch (which) {
        .check_boxes => .{ SSF_AUTOCHECKSELECT, bit2_auto_check_select },
        .icons_only => .{ SSF_ICONSONLY, bit2_icons_only },
        .status_bar => .{ SSF_SHOWSTATUSBAR, bit2_status_bar },
        else => null,
    };
    if (second) |m| {
        if (on) ss.flags2 |= m[1];
        return SHGetSetSettings(&ss, m[0], 1);
    }
    // 第一个；单击打开、删除确认的位是反的
    const mask, const bit, const inverted = switch (which) {
        .hidden => .{ SSF_SHOWALLOBJECTS, bit_all_objects, false },
        .protected => .{ SSF_SHOWSUPERHIDDEN, bit_super_hidden, false },
        .ext => .{ SSF_SHOWEXTENSIONS, bit_extensions, false },
        .comp_color => .{ SSF_SHOWCOMPCOLOR, bit_comp_color, false },
        .info_tip => .{ SSF_SHOWINFOTIP, bit_info_tip, false },
        .single_click => .{ SSF_DOUBLECLICKINWEBVIEW, bit_double_click, true },
        .confirm_delete => .{ SSF_NOCONFIRMRECYCLE, bit_no_confirm_recycle, true },
        else => unreachable,
    };
    if (on != inverted) ss.flags |= bit;
    SHGetSetSettings(&ss, mask, 1);
}

// ---------------------------------------------------------------- 主题

pub const ThemeMode = enum(u32) { system = 0, light = 1, dark = 2, black = 3, warm = 4 };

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

/// 强调色跟随系统（默认），关掉就固定用 zfe 的蓝色。HKCU\Software\zfe 的 SystemAccent（DWORD）。
pub fn readSystemAccent() bool {
    return (win32.readUserDword(zfe_key, L("SystemAccent")) orelse 1) != 0;
}

pub fn writeSystemAccent(on: bool) void {
    const v: u32 = @intFromBool(on);
    _ = win32.RegSetKeyValueW(win32.HKEY_CURRENT_USER, zfe_key, L("SystemAccent"), win32.REG_DWORD, &v, @sizeOf(u32));
}

// ---------------------------------------------------------------- 界面语言

/// HKCU\Software\zfe 的 Language（DWORD）：0 跟随系统（默认），1 中文，2 英文。
pub const Language = enum(u32) { system = 0, chinese = 1, english = 2 };

pub fn readLanguage() Language {
    const v = win32.readUserDword(zfe_key, L("Language")) orelse return .system;
    return std.enums.fromInt(Language, v) orelse .system;
}

pub fn writeLanguage(l: Language) void {
    const v: u32 = @backingInt(l);
    _ = win32.RegSetKeyValueW(win32.HKEY_CURRENT_USER, zfe_key, L("Language"), win32.REG_DWORD, &v, @sizeOf(u32));
}

extern "kernel32" fn GetUserDefaultUILanguage() callconv(.winapi) u16;

/// 这个设置下用不用英文界面。跟随系统：Windows 的界面语言是中文（任何一种）就用中文，否则英文。
pub fn englishFor(l: Language) bool {
    return switch (l) {
        .chinese => false,
        .english => true,
        // LANGID 低 10 位是主语言，LANG_CHINESE = 0x04（简体、繁体都是）
        .system => (GetUserDefaultUILanguage() & 0x3FF) != 0x04,
    };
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
