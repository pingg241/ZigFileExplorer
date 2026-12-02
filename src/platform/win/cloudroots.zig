//! 导航窗格里的云盘（OneDrive、Dropbox、Google Drive……）：资源管理器怎么知道它们，我们就怎么读。
//!
//! 云存储提供程序按微软的文档在注册表里登记一个外壳文件夹，资源管理器据此把它放进导航窗格
//! （https://learn.microsoft.com/en-us/windows/win32/shell/integrate-cloud-storage）：
//!   HKCU\Software\Microsoft\Windows\CurrentVersion\Explorer\Desktop\NameSpace\{CLSID}
//!   HKCU\Software\Classes\CLSID\{CLSID}
//!       (默认)                         显示名（“OneDrive - Personal”）
//!       System.IsPinnedToNameSpaceTree  REG_DWORD，1 = 显示在导航窗格
//!       SortOrderIndex                  REG_DWORD，导航窗格里的位置
//!       Instance\InitPropertyBag\TargetFolderPath  REG_EXPAND_SZ，同步文件夹的路径
//! 只认有 TargetFolderPath 的（真对应一个文件夹的），其余的 NameSpace 项（控制面板之类）跳过。
//!
//! 资源管理器自己是枚举桌面外壳文件夹（SHCONTF_NAVIGATION_ENUM）拿到这些项的；
//! 基准第 25 节把两种做法比过，`shellNavItems` 留着给基准用。
//!
//! 文件的同步状态从目录枚举已经拿到的属性里读，不用另外查（规则见 core/entries.zig 的 cloudState）。

const std = @import("std");
const core = @import("core");
const win32 = @import("win32.zig");

const L = std.unicode.utf8ToUtf16LeStringLiteral;
const Allocator = std.mem.Allocator;

pub const Root = struct {
    label: []u16,
    /// 规范化 Win32 路径（没有末尾的 `\`）
    path: []u16,
    /// “::{CLSID}”，拿系统图标用
    shell_id: [40]u16,
    shell_id_len: u8,
    order: u32,

    pub fn shellId(r: *const Root) []const u16 {
        return r.shell_id[0..r.shell_id_len];
    }
};

pub const Roots = struct {
    items: []Root = &.{},

    pub fn deinit(rs: *Roots, gpa: Allocator) void {
        for (rs.items) |r| {
            gpa.free(r.label);
            gpa.free(r.path);
        }
        gpa.free(rs.items);
        rs.* = .{};
    }

    /// `path` 在哪个云盘里（含云盘根目录本身）。
    pub fn rootOf(rs: *const Roots, path: []const u16) ?*const Root {
        for (rs.items) |*r| {
            if (path.len < r.path.len) continue;
            if (!eqlIgnoreCase(path[0..r.path.len], r.path)) continue;
            if (path.len == r.path.len or path[r.path.len] == '\\') return r;
        }
        return null;
    }
};

const KEY_ENUMERATE_SUB_KEYS = 0x0008; // winnt.h
const RRF_RT_REG_EXPAND_SZ = 0x00000004; // winreg.h
const RRF_NOEXPAND = 0x10000000; // winreg.h
extern "advapi32" fn RegEnumKeyExW(win32.HKEY, u32, [*]u16, *u32, ?*u32, ?[*]u16, ?*u32, ?*anyopaque) callconv(.winapi) i32;

const namespace_key = L("Software\\Microsoft\\Windows\\CurrentVersion\\Explorer\\Desktop\\NameSpace");

pub fn list(gpa: Allocator) Allocator.Error!Roots {
    var out: std.ArrayList(Root) = .empty;
    errdefer {
        var rs: Roots = .{ .items = out.items };
        rs.deinit(gpa);
    }
    var ns: ?win32.HKEY = null;
    if (win32.RegOpenKeyExW(win32.HKEY_CURRENT_USER, namespace_key, 0, KEY_ENUMERATE_SUB_KEYS, &ns) != 0) return .{};
    defer _ = win32.RegCloseKey(ns.?);
    var i: u32 = 0;
    while (true) : (i += 1) {
        var name: [64]u16 = undefined;
        var n: u32 = name.len;
        if (RegEnumKeyExW(ns.?, i, &name, &n, null, null, null, null) != 0) break;
        // 只要 {CLSID} 形式的子键
        if (n != 38 or name[0] != '{' or name[37] != '}') continue;
        if (try readRoot(gpa, name[0..38])) |r| {
            out.append(gpa, r) catch |e| {
                gpa.free(r.label);
                gpa.free(r.path);
                return e;
            };
        }
    }
    std.mem.sort(Root, out.items, {}, lessThan);
    return .{ .items = try out.toOwnedSlice(gpa) };
}

fn lessThan(_: void, a: Root, b: Root) bool {
    if (a.order != b.order) return a.order < b.order;
    return std.mem.lessThan(u16, a.label, b.label);
}

fn readRoot(gpa: Allocator, clsid: []const u16) Allocator.Error!?Root {
    var key: [80:0]u16 = @splat(0);
    const prefix = L("Software\\Classes\\CLSID\\");
    @memcpy(key[0..prefix.len], prefix);
    @memcpy(key[prefix.len..][0..clsid.len], clsid);
    const k: [*:0]const u16 = &key;

    var pinned: u32 = 0;
    var cb: u32 = @sizeOf(u32);
    if (win32.RegGetValueW(win32.HKEY_CURRENT_USER, k, L("System.IsPinnedToNameSpaceTree"), win32.RRF_RT_REG_DWORD, null, &pinned, &cb) != 0 or pinned == 0) return null;

    // TargetFolderPath：读原样（不让系统展开），自己 ExpandEnvironmentStringsW
    var bag: [120:0]u16 = @splat(0);
    const suffix = L("\\Instance\\InitPropertyBag");
    const kl = prefix.len + clsid.len;
    @memcpy(bag[0..kl], key[0..kl]);
    @memcpy(bag[kl..][0..suffix.len], suffix);
    var raw: [core.path.max_len]u16 = undefined;
    cb = @sizeOf(@TypeOf(raw));
    if (win32.RegGetValueW(win32.HKEY_CURRENT_USER, &bag, L("TargetFolderPath"), win32.RRF_RT_REG_SZ | RRF_RT_REG_EXPAND_SZ | RRF_NOEXPAND, null, &raw, &cb) != 0) return null;
    raw[raw.len - 1] = 0;
    var expanded: [core.path.max_len]u16 = undefined;
    const en = win32.ExpandEnvironmentStringsW(@ptrCast(&raw), &expanded, expanded.len);
    if (en == 0 or en > expanded.len) return null;
    var p: []const u16 = std.mem.sliceTo(expanded[0..en], 0);
    while (p.len > 3 and p[p.len - 1] == '\\') p = p[0 .. p.len - 1];
    if (core.path.kind(p) == null) return null;

    var label: [128]u16 = undefined;
    cb = @sizeOf(@TypeOf(label));
    var ll: usize = 0;
    if (win32.RegGetValueW(win32.HKEY_CURRENT_USER, k, null, win32.RRF_RT_REG_SZ, null, &label, &cb) == 0 and cb >= 2) {
        ll = std.mem.indexOfScalar(u16, label[0 .. cb / 2], 0) orelse cb / 2;
    }
    const lab: []const u16 = if (ll > 0) label[0..ll] else baseName(p);

    var order: u32 = std.math.maxInt(u32);
    cb = @sizeOf(u32);
    _ = win32.RegGetValueW(win32.HKEY_CURRENT_USER, k, L("SortOrderIndex"), win32.RRF_RT_REG_DWORD, null, &order, &cb);

    var r: Root = .{ .label = undefined, .path = undefined, .shell_id = undefined, .shell_id_len = 40, .order = order };
    r.shell_id[0] = ':';
    r.shell_id[1] = ':';
    @memcpy(r.shell_id[2..40], clsid);
    r.label = try gpa.dupe(u16, lab);
    errdefer gpa.free(r.label);
    r.path = try gpa.dupe(u16, p);
    return r;
}

fn eqlIgnoreCase(a: []const u16, b: []const u16) bool {
    for (a, b) |x, y| {
        const lx = if (x >= 'A' and x <= 'Z') x + 32 else x;
        const ly = if (y >= 'A' and y <= 'Z') y + 32 else y;
        if (lx != ly) return false;
    }
    return true;
}

// ---------------------------------------------------------------- 同步状态

pub const State = core.entries.CloudState;
pub const stateOf = core.entries.cloudState;

pub fn stateLabel(s: State) []const u16 {
    return switch (s) {
        .online => L("仅联机可用"),
        .local => L("在此设备上可用"),
        .pinned => L("始终保留在此设备上"),
    };
}

fn baseName(p: []const u16) []const u16 {
    const cut = std.mem.lastIndexOfScalar(u16, p, '\\') orelse return p;
    return p[cut + 1 ..];
}
