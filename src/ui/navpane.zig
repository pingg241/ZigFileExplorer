//! 左侧导航窗格，布局和 Windows 11 资源管理器一样：
//!   主文件夹：快速访问的文件夹 + 最近使用的文件（recentview.zig）
//!   云盘（OneDrive 等，platform/win/cloudroots.zig）
//!   ──────
//!   桌面 / 下载 / 文档 / 图片 / 音乐 / 视频（已知文件夹，SHGetKnownFolderPath）
//!   快速访问里固定的其他文件夹（和资源管理器共用，后台读出来后再插进来）
//!   回收站
//!   ──────
//!   此电脑 → 各个驱动器 → 文件夹树（点箭头展开，展开时才扫描那一级）
//!   库 → 各个库（platform/win/libraries.zig；点库就是 libview.zig 的合并视图）
//!   网络（networkview.zig：局域网里找到的计算机）
//!   Linux → 已注册的 WSL 发行版（platform/win/wsl.zig）
//!
//! 树按“可见顺序”存成一个扁平数组（深度 + 是否展开），展开就是在后面插入子节点，
//! 收起就是删掉后面深度更大的节点，绘制和命中测试都只是数组下标运算。
//! 子文件夹用和文件列表相同的 NtQueryDirectoryFile 扫描，跳过隐藏和系统文件夹（资源管理器的默认）。
//! 右边缘可以拖动调整宽度。

const std = @import("std");
const core = @import("core");
const i18n = core.i18n;
const win32 = @import("../platform/win/win32.zig");
const d2d = @import("../platform/win/d2d.zig");
const folderscan = @import("folderscan.zig");
const App = @import("App.zig");
const drivesview = @import("drivesview.zig");
const devview = @import("devview.zig");
const icons = @import("icons.zig");
const binview = @import("binview.zig");
const quickaccess = @import("../platform/win/quickaccess.zig");
const cloudroots = @import("../platform/win/cloudroots.zig");
const galleryview = @import("galleryview.zig");
const recentview = @import("recentview.zig");
const libview = @import("libview.zig");
const networkview = @import("networkview.zig");
const wsl = @import("../platform/win/wsl.zig");
const libraries = @import("../platform/win/libraries.zig");

const L = std.unicode.utf8ToUtf16LeStringLiteral;
const Allocator = std.mem.Allocator;

pub const row_h: f32 = 28;
const indent: f32 = 14;
const toggle_w: f32 = 18;
pub const min_w: f32 = 140;
pub const max_w: f32 = 520;
pub const default_w: f32 = 230;
/// 拖动调整宽度的热区（右边缘两侧各几 DIP）
pub const grip: f32 = 4;

pub const Kind = enum { recent, gallery, cloud, known, pinned, bin, separator, computer, drive, folder, libraries, library, network, linux, distro, profile, control, device };

/// 树上显示的名字：固定的那些（回收站、此电脑、桌面……）存的是中文，英文界面画英文。
/// 这样切换语言不用重建树；文件夹自己的名字原样。
pub fn displayLabel(n: Node) []const u16 {
    return switch (n.kind) {
        .recent, .gallery, .known, .bin, .computer, .libraries, .network, .control => i18n.tr16(n.label),
        else => n.label,
    };
}

pub const Node = struct {
    kind: Kind,
    depth: u8,
    expanded: bool = false,
    /// null = 还没展开过，不知道有没有子文件夹（先画箭头，和资源管理器一样）
    has_children: ?bool = null,
    /// 规范化 Win32 路径；“此电脑”是空串
    path: []u16,
    label: []u16,
    /// 云盘节点的“::{CLSID}”（拿系统图标用；指向 App.cloud 里的字符串）
    shell_id: []const u16 = &.{},
    /// “最近使用的文件”节点：拿哪个文件夹的系统图标（自己分配的）
    icon_path: []const u16 = &.{},
    /// “显示所有文件夹”加出来的顶层节点（关掉时连同子树删掉）
    extra: bool = false,
    custom_folder_icon: bool = false,
    pending_scan: ?u64 = null,
};

pub const Pane = struct {
    nodes: std.ArrayList(Node) = .empty,
    scroll: f32 = 0,
    width: f32 = default_w,
    /// 正在拖动右边缘：鼠标相对边缘的偏移
    drag: ?f32 = null,
    /// 正在拖动滚动条的滑块：鼠标相对滑块顶边的偏移
    bar_grab: ?f32 = null,
    /// App 里的库列表（“库”节点展开时用）
    libs: ?*const libraries.Libs = null,
    /// “显示所有文件夹”：多出用户文件夹、控制面板，树里列隐藏文件夹
    show_all: bool = false,
    /// “隐藏空的驱动器”（文件夹选项）
    hide_empty: bool = true,
    scans: ?*folderscan.Mailbox = null,
    reveal_waiting: ?u64 = null,

    pub fn stopScans(pane: *Pane) void {
        if (pane.scans) |scans| scans.close();
        pane.scans = null;
    }

    pub fn deinit(pane: *Pane, gpa: Allocator) void {
        pane.stopScans();
        for (pane.nodes.items) |n| freeNode(gpa, n);
        pane.nodes.deinit(gpa);
    }

    /// 建立初始的树：已知文件夹、分隔线、此电脑（展开，列出驱动器）。
    pub fn init(pane: *Pane, gpa: Allocator) !void {
        const known = [_]struct { id: *const std.os.windows.GUID, label: []const u16 }{
            .{ .id = &win32.FOLDERID_Desktop, .label = L("桌面") },
            .{ .id = &win32.FOLDERID_Downloads, .label = L("下载") },
            .{ .id = &win32.FOLDERID_Documents, .label = L("文档") },
            .{ .id = &win32.FOLDERID_Pictures, .label = L("图片") },
            .{ .id = &win32.FOLDERID_Music, .label = L("音乐") },
            .{ .id = &win32.FOLDERID_Videos, .label = L("视频") },
        };
        for (known) |k| {
            var raw: ?[*:0]u16 = null;
            if (win32.SHGetKnownFolderPath(k.id, 0, null, &raw) < 0) continue;
            defer win32.CoTaskMemFree(raw);
            const p = std.mem.span(raw orelse continue);
            if (core.path.kind(p) == null) continue;
            try pane.add(gpa, pane.nodes.items.len, .known, 0, p, k.label);
        }
        try pane.add(gpa, pane.nodes.items.len, .bin, 0, binview.path, L("回收站"));
        pane.nodes.items[pane.nodes.items.len - 1].has_children = false;
        try pane.add(gpa, pane.nodes.items.len, .separator, 0, &.{}, &.{});
        try pane.add(gpa, pane.nodes.items.len, .computer, 0, &.{}, L("此电脑"));
        try pane.expand(gpa, pane.nodes.items.len - 1);
    }

    fn add(pane: *Pane, gpa: Allocator, at: usize, kind: Kind, depth: u8, path: []const u16, label: []const u16) !void {
        const p = try gpa.dupe(u16, path);
        errdefer gpa.free(p);
        const l = try gpa.dupe(u16, label);
        errdefer gpa.free(l);
        try pane.nodes.insert(gpa, at, .{ .kind = kind, .depth = depth, .path = p, .label = l });
    }

    fn freeNode(gpa: Allocator, n: Node) void {
        gpa.free(n.path);
        gpa.free(n.label);
        if (n.icon_path.len > 0) gpa.free(n.icon_path);
    }

    pub fn toggle(pane: *Pane, gpa: Allocator, i: usize) !void {
        pane.reveal_waiting = null;
        const node = pane.nodes.items[i];
        if (node.expanded or node.pending_scan != null) pane.collapse(gpa, i) else try pane.expand(gpa, i);
    }

    pub fn collapse(pane: *Pane, gpa: Allocator, i: usize) void {
        const node = &pane.nodes.items[i];
        if (node.pending_scan != null and pane.reveal_waiting == node.pending_scan) pane.reveal_waiting = null;
        node.pending_scan = null;
        node.expanded = false;
        var end = i + 1;
        while (end < pane.nodes.items.len and pane.nodes.items[end].depth > node.depth) : (end += 1) {
            freeNode(gpa, pane.nodes.items[end]);
        }
        pane.nodes.replaceRangeAssumeCapacity(i + 1, end - (i + 1), &.{});
    }

    /// 插上 / 拔掉了手机这类设备：“此电脑”展开着就重新展开一次。
    pub fn devicesChanged(pane: *Pane, gpa: Allocator) void {
        for (pane.nodes.items, 0..) |n, i| if (n.kind == .computer) {
            if (n.expanded) {
                pane.collapse(gpa, i);
                pane.expand(gpa, i) catch {};
            }
            return;
        };
    }

    /// 展开第 i 个节点：列出它下面的子文件夹（“此电脑”列出驱动器），插在它后面。
    pub fn expand(pane: *Pane, gpa: Allocator, i: usize) !void {
        const node = pane.nodes.items[i];
        if (node.expanded or node.pending_scan != null or node.depth == std.math.maxInt(u8) or node.kind == .separator or node.kind == .bin or node.kind == .recent or node.kind == .gallery or node.kind == .library or node.kind == .network or node.kind == .control or node.kind == .device) return;
        const depth = node.depth + 1;
        var at = i + 1;
        if (node.kind == .libraries) {
            if (pane.libs) |libs| for (libs.items) |l| {
                var pb: [300]u16 = undefined;
                const p = libview.pathOf(&pb, l.label) orelse continue;
                try pane.add(gpa, at, .library, depth, p, l.label);
                pane.nodes.items[at].has_children = false;
                pane.nodes.items[at].icon_path = gpa.dupe(u16, l.file) catch &.{};
                at += 1;
            };
        } else if (node.kind == .linux) {
            if (wsl.Reader.open()) |r| {
                var reader = r;
                defer reader.close();
                var name: [256]u16 = undefined;
                var path_buf: [300]u16 = undefined;
                while (reader.next(&name)) |distro| {
                    const child = core.path.join(&path_buf, node.path, distro) catch continue;
                    try pane.add(gpa, at, .distro, depth, child, distro);
                    at += 1;
                }
            }
        } else if (node.kind == .computer) {
            const mask = win32.GetLogicalDrives();
            for (0..26) |l| {
                if (mask & (@as(u32, 1) << @intCast(l)) == 0) continue;
                if (drivesview.hiddenInNav(pane.hide_empty, @intCast(l))) continue;
                const root = [_]u16{ 'A' + @as(u16, @intCast(l)), ':', '\\' };
                var lbuf: [80]u16 = undefined;
                try pane.add(gpa, at, .drive, depth, &root, driveLabel(&lbuf, root[0]));
                at += 1;
            }
            // 手机、相机（devview.zig 在后台列出来的）
            for (devview.names()) |d| {
                var pb: [600]u16 = undefined;
                const p = core.path.join(&pb, devview.computer, d.name) catch continue;
                try pane.add(gpa, at, .device, depth, p, d.name);
                pane.nodes.items[at].has_children = false;
                pane.nodes.items[at].shell_id = d.parsing;
                at += 1;
            }
        } else {
            const scans = pane.scans orelse return;
            var visibility = core.entries.getVisibility();
            if (!pane.show_all) visibility.hide_hidden = true;
            pane.nodes.items[i].pending_scan = try scans.start(.sidebar, node.path, .{ .visibility = visibility, .hide_system = !pane.show_all });
            return;
        }
        pane.nodes.items[i].expanded = true;
        pane.nodes.items[i].has_children = at > i + 1;
    }

    fn insertFolders(pane: *Pane, gpa: Allocator, i: usize, list: *const core.entries.List) !void {
        const node = pane.nodes.items[i];
        if (list.order.items.len == 0) {
            pane.nodes.items[i].expanded = true;
            pane.nodes.items[i].has_children = false;
            return;
        }
        const out = try gpa.alloc(u16, core.path.max_len);
        defer gpa.free(out);
        var children: std.ArrayList(Node) = .empty;
        defer children.deinit(gpa);
        errdefer for (children.items) |child| freeNode(gpa, child);
        try children.ensureTotalCapacity(gpa, list.order.items.len);
        const attrs = list.items.items(.attrs);
        for (list.order.items) |idx| {
            const name = list.name(idx);
            const path = core.path.join(out, node.path, name) catch continue;
            const child_path = try gpa.dupe(u16, path);
            errdefer gpa.free(child_path);
            const label = try gpa.dupe(u16, name);
            children.appendAssumeCapacity(.{
                .kind = .folder,
                .depth = node.depth + 1,
                .path = child_path,
                .label = label,
                .custom_folder_icon = attrs[idx].READONLY or attrs[idx].SYSTEM,
            });
        }
        try pane.nodes.insertSlice(gpa, i + 1, children.items);
        pane.nodes.items[i].expanded = true;
        pane.nodes.items[i].has_children = children.items.len != 0;
    }

    /// 和当前路径相同的节点（高亮用）。优先找树里的，找不到再用上面的已知文件夹。
    pub fn current(pane: *const Pane, path: []const u16) ?usize {
        var fallback: ?usize = null;
        for (pane.nodes.items, 0..) |n, i| {
            if (n.kind == .separator) continue;
            if (n.path.len != path.len or !eqlIgnoreCase(n.path, path)) continue;
            if (n.kind == .known or n.kind == .pinned or n.kind == .cloud) {
                if (fallback == null) fallback = i;
                continue;
            }
            return i;
        }
        return fallback;
    }

    /// 换上新的快速访问列表：去掉旧的固定项（连同展开的子节点），插到已知文件夹后面；
    /// 和已知文件夹重复的（桌面、下载……默认就是固定的）不再列一遍。
    pub fn setPinned(pane: *Pane, gpa: Allocator, items: []const quickaccess.Item) void {
        var i: usize = 0;
        while (i < pane.nodes.items.len) {
            if (pane.nodes.items[i].kind != .pinned) {
                i += 1;
                continue;
            }
            pane.collapse(gpa, i);
            freeNode(gpa, pane.nodes.orderedRemove(i));
        }
        var at: usize = 0;
        for (pane.nodes.items, 0..) |n, k| {
            if (n.kind == .known) at = k + 1;
        }
        outer: for (items) |it| {
            if (it.favorite) continue; // 收藏的文件只在主文件夹里显示（资源管理器的导航窗格也没有）
            if (core.path.kind(it.path) == null) continue;
            for (pane.nodes.items) |n| {
                if ((n.kind == .known or n.kind == .pinned) and eqlIgnoreCase(n.path, it.path)) continue :outer;
            }
            pane.add(gpa, at, .pinned, 0, it.path, it.label) catch return;
            at += 1;
        }
    }

    /// 最上面一组：“主文件夹”和云盘，后面一条分隔线（资源管理器里 OneDrive 和“主文件夹”在同一组）。
    /// `recent_dir` 是“最近使用的项目”文件夹的真实路径（旧版系统取不到主文件夹图标时用它作为后备）。
    pub fn setTop(pane: *Pane, gpa: Allocator, recent_dir: []const u16, pictures_dir: []const u16, roots: []const cloudroots.Root) void {
        pane.add(gpa, 0, .recent, 0, recentview.home_path, L("主文件夹")) catch return;
        pane.nodes.items[0].has_children = false;
        pane.nodes.items[0].icon_path = gpa.dupe(u16, recent_dir) catch &.{};
        var at: usize = 1;
        // “图库”在“主文件夹”下面（Windows 11），旧版系统取不到图库图标时用“图片”文件夹的图标
        if (pictures_dir.len > 0) {
            pane.add(gpa, at, .gallery, 0, galleryview.path, L("图库")) catch return;
            pane.nodes.items[at].has_children = false;
            pane.nodes.items[at].icon_path = gpa.dupe(u16, pictures_dir) catch &.{};
            at += 1;
        }
        for (roots) |*r| {
            pane.add(gpa, at, .cloud, 0, r.path, r.label) catch return;
            pane.nodes.items[at].shell_id = r.shellId();
            at += 1;
        }
        pane.add(gpa, at, .separator, 0, &.{}, &.{}) catch {};
    }

    /// 打开 / 关掉“显示所有文件夹”：在回收站后面加上用户文件夹和控制面板（关掉时删掉），
    /// 已经展开的文件夹收起重展（隐藏文件夹列不列变了）。
    /// 换了界面语言：驱动器名（“本地磁盘 (C:)”）是展开时拼好的，把展开着的此电脑重列一遍。
    pub fn relabel(pane: *Pane, gpa: Allocator) void {
        for (pane.nodes.items, 0..) |n, i| {
            if (n.kind == .computer and n.expanded) {
                pane.collapse(gpa, i);
                pane.expand(gpa, i) catch {};
                return;
            }
        }
    }

    pub fn setShowAll(pane: *Pane, gpa: Allocator, on: bool) void {
        if (pane.show_all == on) return;
        pane.show_all = on;
        // 先删掉之前加的（连同展开的子树）
        var i: usize = 0;
        while (i < pane.nodes.items.len) {
            if (pane.nodes.items[i].extra) {
                pane.collapse(gpa, i);
                freeNode(gpa, pane.nodes.orderedRemove(i));
            } else i += 1;
        }
        // 已展开的普通文件夹按新规则重列；从父节点开始，不再扫描即将移除的子节点。
        i = 0;
        while (i < pane.nodes.items.len) : (i += 1) {
            const n = pane.nodes.items[i];
            switch (n.kind) {
                .folder, .drive, .known, .pinned, .profile, .cloud, .distro => {
                    pane.nodes.items[i].has_children = null;
                    if (n.expanded or n.pending_scan != null) {
                        pane.collapse(gpa, i);
                        pane.expand(gpa, i) catch {};
                    }
                },
                else => {},
            }
        }
        if (!on) return;
        var at: usize = blk: {
            for (pane.nodes.items, 0..) |n, k| if (n.kind == .bin) break :blk k + 1;
            break :blk pane.nodes.items.len;
        };
        var raw: ?[*:0]u16 = null;
        if (win32.SHGetKnownFolderPath(&win32.FOLDERID_Profile, 0, null, &raw) >= 0) {
            defer win32.CoTaskMemFree(raw);
            if (raw) |r| {
                const p = std.mem.span(r);
                const name = if (std.mem.lastIndexOfScalar(u16, p, '\\')) |c| p[c + 1 ..] else p;
                if (core.path.kind(p) != null) {
                    pane.add(gpa, at, .profile, 0, p, name) catch return;
                    pane.nodes.items[at].extra = true;
                    at += 1;
                }
            }
        }
        pane.add(gpa, at, .control, 0, &.{}, L("控制面板")) catch return;
        pane.nodes.items[at].extra = true;
        pane.nodes.items[at].has_children = false;
    }

    /// 最下面加“库”（资源管理器里库在“此电脑”后面）。不展开，点箭头才列出各个库。
    pub fn setLibraries(pane: *Pane, gpa: Allocator, libs: *const libraries.Libs) void {
        pane.libs = libs;
        if (libs.items.len == 0) return;
        pane.add(gpa, pane.nodes.items.len, .libraries, 0, libview.root, L("库")) catch return;
        pane.nodes.items[pane.nodes.items.len - 1].icon_path = gpa.dupe(u16, libs.dir) catch &.{};
    }

    /// “网络”（点它才在局域网里找计算机，不展开）。
    pub fn addNetwork(pane: *Pane, gpa: Allocator) void {
        pane.add(gpa, pane.nodes.items.len, .network, 0, networkview.path, L("网络")) catch return;
        pane.nodes.items[pane.nodes.items.len - 1].has_children = false;
    }

    /// 在可见时列出 WSL 的发行版；启动时和手动刷新时检查注册表。
    pub fn refreshLinux(pane: *Pane, gpa: Allocator) void {
        const available = wsl.available();
        for (pane.nodes.items, 0..) |n, i| {
            if (n.kind != .linux) continue;
            if (!available) {
                pane.collapse(gpa, i);
                freeNode(gpa, pane.nodes.orderedRemove(i));
            } else if (n.expanded) {
                pane.collapse(gpa, i);
                pane.expand(gpa, i) catch {};
            } else {
                pane.nodes.items[i].has_children = true;
            }
            return;
        }
        if (available) pane.add(gpa, pane.nodes.items.len, .linux, 0, wsl.root(), wsl.label) catch {};
    }

    /// 展开到 `path`（“此电脑”→ 驱动器 → 一层层文件夹），返回它的节点；中途某一层不在树里
    /// （隐藏 / 系统文件夹不列）就停在最深的那一层。只认盘符路径。
    pub fn reveal(pane: *Pane, gpa: Allocator, path: []const u16) ?usize {
        pane.reveal_waiting = null;
        if (path.len < 2 or path[1] != ':') return null;
        var i: usize = blk: {
            for (pane.nodes.items, 0..) |n, k| if (n.kind == .computer) break :blk k;
            return null;
        };
        pane.expand(gpa, i) catch return null;
        i = blk: {
            var k = i + 1;
            while (k < pane.nodes.items.len and pane.nodes.items[k].depth > pane.nodes.items[i].depth) : (k += 1) {
                const n = pane.nodes.items[k];
                if (n.kind == .drive and eqlIgnoreCase(n.path[0..2], path[0..2])) break :blk k;
            }
            return null;
        };
        while (true) {
            const np = pane.nodes.items[i].path;
            // np 是 path 的前缀：驱动器是 "C:"，文件夹不带末尾的 ''
            const start = if (np.len > 0 and np[np.len - 1] == '\\') np.len else np.len + 1;
            if (start >= path.len) return i;
            const rest = path[start..];
            const end = start + (std.mem.indexOfScalar(u16, rest, '\\') orelse rest.len);
            const want = path[0..end];
            pane.expand(gpa, i) catch return i;
            if (pane.nodes.items[i].pending_scan) |id| {
                pane.reveal_waiting = id;
                return i;
            }
            const d = pane.nodes.items[i].depth;
            var k = i + 1;
            const next: ?usize = while (k < pane.nodes.items.len and pane.nodes.items[k].depth > d) : (k += 1) {
                const n = pane.nodes.items[k];
                if (n.depth == d + 1 and n.path.len == want.len and eqlIgnoreCase(n.path, want)) break k;
            } else null;
            i = next orelse return i;
        }
    }

    pub fn contentHeight(pane: *const Pane) f32 {
        var h: f32 = 0;
        for (pane.nodes.items) |n| h += nodeHeight(n);
        return h + 8;
    }
};

fn pendingIndex(pane: *const Pane, id: u64) ?usize {
    for (pane.nodes.items, 0..) |n, i| {
        if (n.pending_scan == id) return i;
    }
    return null;
}

test "navigation scan follows the token, not the old row index" {
    const gpa = std.testing.allocator;
    var pane: Pane = .{};
    defer pane.deinit(gpa);
    try pane.add(gpa, 0, .folder, 0, L("C:\\old"), L("old"));
    pane.nodes.items[0].pending_scan = 7;
    try pane.add(gpa, 0, .folder, 0, L("C:\\other"), L("other"));
    try std.testing.expectEqual(@as(?usize, 1), pendingIndex(&pane, 7));
    pane.collapse(gpa, 1);
    pane.nodes.items[1].pending_scan = 8;
    try std.testing.expectEqual(@as(?usize, null), pendingIndex(&pane, 7));
    try std.testing.expectEqual(@as(?usize, 1), pendingIndex(&pane, 8));
}

pub fn onScanDone(self: *App, job: *const folderscan.Job) void {
    const pane = &self.nav;
    const i = pendingIndex(pane, job.id) orelse return; // 节点已收起、删除或重新展开。
    pane.nodes.items[i].pending_scan = null;
    const resume_reveal = pane.reveal_waiting == job.id;
    if (resume_reveal) pane.reveal_waiting = null;
    defer self.invalidate();
    if (job.failure) |e| return self.setNotice("无法展开文件夹（{t}）", .{e}, true);
    pane.insertFolders(self.gpa, i, &job.list) catch |e| return self.report(e);
    clampScroll(self);
    if (resume_reveal) self.expandNavToCurrent();
}

fn nodeHeight(n: Node) f32 {
    return if (n.kind == .separator) 13 else row_h;
}

fn eqlIgnoreCase(a: []const u16, b: []const u16) bool {
    for (a, b) |x, y| {
        const lx = if (x >= 'A' and x <= 'Z') x + 32 else x;
        const ly = if (y >= 'A' and y <= 'Z') y + 32 else y;
        if (lx != ly) return false;
    }
    return true;
}

/// “本地磁盘 (C:)” / “卷标 (D:)” / “E:”。只对本机硬盘和可移动盘读卷标：
/// 网络盘和光驱读卷标可能要等很久（断开的网络驱动器会卡住 UI）。
fn driveLabel(buf: *[80]u16, letter: u16) []const u16 {
    const root = [_:0]u16{ letter, ':', '\\' };
    const t = win32.GetDriveTypeW(&root);
    var name: [64]u16 = undefined;
    var n: usize = 0;
    if (t == win32.DRIVE_FIXED or t == win32.DRIVE_REMOVABLE) {
        if (win32.GetVolumeInformationW(&root, &name, name.len, null, null, null, null, 0).toBool()) {
            n = std.mem.indexOfScalar(u16, &name, 0) orelse 0;
        }
    }
    const base: []const u16 = if (n > 0) name[0..n] else switch (t) {
        win32.DRIVE_FIXED => i18n.T("本地磁盘"),
        win32.DRIVE_REMOVABLE => i18n.T("U 盘"),
        win32.DRIVE_REMOTE => i18n.T("网络驱动器"),
        win32.DRIVE_CDROM => i18n.T("光驱"),
        else => i18n.T("驱动器"),
    };
    var w: usize = 0;
    for (base) |c| {
        if (w >= 70) break;
        buf[w] = c;
        w += 1;
    }
    for ([_]u16{ ' ', '(', letter, ':', ')' }) |c| {
        buf[w] = c;
        w += 1;
    }
    return buf[0..w];
}

// ---------------------------------------------------------------- 几何、命中、绘制

pub fn top() f32 {
    return App.chrome_h;
}

pub fn bottom(self: *const App) f32 {
    return self.height - self.statusH();
}

fn maxScroll(self: *const App) f32 {
    return @max(0, self.nav.contentHeight() - (bottom(self) - top()));
}

/// 滚到让节点 i 露出来（已经看得见就不动）。
pub fn scrollTo(self: *App, i: usize) void {
    const y = nodeTop(self, i);
    const view_h = bottom(self) - top();
    if (y < top()) self.nav.scroll -= top() - y + 4 else if (y + row_h > bottom(self)) self.nav.scroll += y + row_h - bottom(self) + 4;
    if (view_h > 0) clampScroll(self);
}

pub fn clampScroll(self: *App) void {
    self.nav.scroll = std.math.clamp(self.nav.scroll, 0, maxScroll(self));
}

/// 节点 i 的纵向位置（窗口坐标）。
fn nodeTop(self: *const App, i: usize) f32 {
    var y = top() + 4 - self.nav.scroll;
    for (self.nav.nodes.items[0..i]) |n| y += nodeHeight(n);
    return y;
}

/// 节点 i 那一行的位置（窗口坐标，可能在窗格外面）。
pub fn nodeRect(self: *const App, i: usize) d2d.RectF {
    const t = nodeTop(self, i);
    return .{ .left = 0, .top = t, .right = self.nav.width - grip, .bottom = t + nodeHeight(self.nav.nodes.items[i]) };
}

/// 滚动条占的宽度（从窗格右边缘往里，躲开拖宽度的那条缝）。
const bar_zone: f32 = 12;

/// 滚动条滑块（内容放得下时没有）。wide = 鼠标在上面或正在拖：加粗，和文件列表的滚动条一样。
pub fn thumbRect(self: *const App, wide: bool) ?d2d.RectF {
    const view_h = bottom(self) - top();
    const content_h = self.nav.contentHeight();
    if (content_h <= view_h or view_h <= 0) return null;
    const inset: f32 = 3;
    const track_h = view_h - 2 * inset;
    const thumb_h = @max(32, track_h * view_h / content_h);
    const ms = maxScroll(self);
    const frac = if (ms > 0) self.nav.scroll / ms else 0;
    const t = top() + inset + (track_h - thumb_h) * frac;
    const right = self.nav.width - grip - 1;
    const w: f32 = if (wide) 7 else 3;
    return .{ .left = right - w, .top = t, .right = right, .bottom = t + thumb_h };
}

/// 拖滑块：滑块顶边移到 thumb_top（窗口坐标）。
pub fn dragThumbTo(self: *App, thumb_top: f32) void {
    const t = thumbRect(self, true) orelse return;
    const inset: f32 = 3;
    const room = (bottom(self) - top() - 2 * inset) - (t.bottom - t.top);
    if (room <= 0) return;
    const frac = std.math.clamp((thumb_top - top() - inset) / room, 0, 1);
    self.nav.scroll = frac * maxScroll(self);
    self.invalidate();
}

/// 导航窗格里的命中测试（x < 窗格宽度，y 在窗格的纵向范围内）。
pub fn hitTest(self: *const App, x: f32, y: f32) App.Hit {
    if (x >= self.nav.width - grip - bar_zone and thumbRect(self, false) != null) return .nav_scrollbar;
    var ny = top() + 4 - self.nav.scroll;
    for (self.nav.nodes.items, 0..) |n, i| {
        if (y < ny) break;
        const h = nodeHeight(n);
        if (y < ny + h) {
            if (n.kind == .separator) return .nav_blank;
            const tx = 6 + @as(f32, @floatFromInt(n.depth)) * indent;
            if (canExpand(n) and x >= tx and x < tx + toggle_w) return .{ .nav_toggle = @intCast(i) };
            return .{ .nav_row = @intCast(i) };
        }
        ny += h;
    }
    return .nav_blank;
}

pub fn canExpand(n: Node) bool {
    return n.kind != .separator and (n.has_children orelse true);
}

pub fn onMouseDown(self: *App, hit: App.Hit) void {
    switch (hit) {
        .nav_scrollbar => {
            const t = thumbRect(self, true) orelse return;
            const y = self.mouse_y;
            if (y >= t.top and y < t.bottom) {
                self.nav.bar_grab = y - t.top;
                _ = win32.SetCapture(self.hwnd);
            } else {
                // 点轨道空白处：翻一页（和系统滚动条一致）
                const page = bottom(self) - top() - row_h;
                self.nav.scroll += if (y < t.top) -page else page;
                clampScroll(self);
            }
        },
        .nav_toggle => |i| {
            self.nav.toggle(self.gpa, i) catch |e| return self.setNotice("无法展开文件夹（{t}）", .{e}, true);
            clampScroll(self);
        },
        .nav_row => |i| {
            const n = self.nav.nodes.items[i];
            if (n.kind == .control) {
                // 控制面板不是文件夹，交给系统打开（和资源管理器里点它一样开控制面板窗口）
                _ = win32.ShellExecuteW(self.hwnd, null, L("control.exe"), null, null, win32.SW_SHOWNORMAL);
                return;
            }
            if (self.path.items.len == n.path.len and eqlIgnoreCase(self.path.items, n.path)) return;
            // 先复制：节点数组之后可能变化
            const target = self.gpa.dupe(u16, n.path) catch return;
            defer self.gpa.free(target);
            self.navigate(target, .push) catch |e| self.report(e);
        },
        else => {},
    }
    self.invalidate();
}

/// 双击节点文字：展开或收起（和资源管理器一样）。
pub fn onDoubleClick(self: *App, hit: App.Hit) void {
    if (hit == .nav_row and canExpand(self.nav.nodes.items[hit.nav_row])) {
        self.nav.toggle(self.gpa, hit.nav_row) catch |e| return self.setNotice("无法展开文件夹（{t}）", .{e}, true);
        clampScroll(self);
        self.invalidate();
    }
}

pub fn onWheel(self: *App, lines_delta: f32) void {
    self.nav.scroll -= lines_delta * row_h;
    clampScroll(self);
    self.invalidate();
}

pub fn paint(self: *App, p: App.Painter, hit: App.Hit) void {
    const pal = self.pal;
    const w = self.nav.width;
    const t = top();
    const b = bottom(self);
    p.fill(.{ .left = 0, .top = t, .right = w, .bottom = b }, pal.toolbar);
    p.vline(w - 0.5, t, b, pal.line);
    p.rt.pushClip(.{ .left = 0, .top = t, .right = w - 1, .bottom = b });
    defer p.rt.popClip();

    defer paintScrollbar(self, p, hit);
    const cur = self.nav.current(self.path.items);
    var y = t + 4 - self.nav.scroll;
    for (self.nav.nodes.items, 0..) |n, i| {
        if (y > b) break;
        const h = nodeHeight(n);
        defer y += h;
        if (y + h < t) continue;
        if (n.kind == .separator) {
            p.hline(12, w - 12, y + h / 2, pal.line);
            continue;
        }
        const row: d2d.RectF = .{ .left = 4, .top = y + 1, .right = w - 5, .bottom = y + h - 1 };
        const is_cur = cur == i;
        const hovered = (hit == .nav_row and hit.nav_row == i) or (hit == .nav_toggle and hit.nav_toggle == i);
        if (is_cur) {
            p.fillRound(row, App.corner, if (hovered) pal.sel_hover else pal.sel);
        } else if (hovered) {
            p.fillRound(row, App.corner, pal.hover);
        }

        const x0 = 6 + @as(f32, @floatFromInt(n.depth)) * indent;
        if (canExpand(n)) {
            const tr: d2d.RectF = .{ .left = x0, .top = y, .right = x0 + toggle_w, .bottom = y + h };
            if (hit == .nav_toggle and hit.nav_toggle == i) p.fillRound(App.insetRect(tr, 3), App.corner, pal.press);
            if (n.pending_scan != null) {
                p.text(i18n.T("…"), self.gfx.text, tr, pal.text2);
            } else if (self.gfx.chevron) |f| {
                // ChevronRight E76C / ChevronDown E70D（Segoe Fluent Icons / MDL2 Assets）
                const g = [1]u16{if (n.expanded) 0xE70D else 0xE76C};
                p.text(&g, f, tr, pal.text2);
            } else {
                p.text(if (n.expanded) L("▾") else L("▸"), self.gfx.text, tr, pal.text2);
            }
        }
        const ix = x0 + toggle_w + 2;
        const cy = y + h / 2;
        if (!self.drawSystemIcon(p, iconAsk(n), ix, cy, 1)) switch (n.kind) {
            .drive, .computer, .device => App.drawDriveIcon(p, pal, ix, cy),
            else => App.drawFolderIcon(p, pal, ix, cy),
        };
        p.text(displayLabel(n), self.gfx.text, .{ .left = ix + 24, .top = y, .right = w - 10, .bottom = y + h }, pal.text);
    }
}

fn paintScrollbar(self: *App, p: App.Painter, hit: App.Hit) void {
    const active = hit == .nav_scrollbar or self.nav.bar_grab != null;
    const r = thumbRect(self, active) orelse return;
    const pal = self.pal;
    if (active) p.fillRound(.{ .left = r.left - 2, .top = top() + 1, .right = r.right + 2, .bottom = bottom(self) - 1 }, 4, pal.track);
    p.fillRound(r, (r.right - r.left) / 2, if (active) pal.thumb_hover else pal.thumb);
}

/// 导航树里一个节点用哪个系统图标：已知文件夹（桌面、下载…）按路径取，才能拿到它们各自的图标。
fn iconAsk(n: Node) icons.Ask {
    return switch (n.kind) {
        .drive => .{ .kind = .drive, .id = n.path[0..@min(2, n.path.len)] },
        .computer => .{ .kind = .shell, .id = icons.namespace.this_pc },
        .bin => .{ .kind = .shell, .id = icons.namespace.recycle_bin },
        // shlguid.h：CLSID_ControlPanel
        .control => .{ .kind = .shell, .id = L("::{21EC2020-3AEA-1069-A2DD-08002B30309D}") },
        .cloud => .{ .kind = .shell, .id = n.shell_id },
        .device => if (n.shell_id.len > 0) .{ .kind = .shell, .id = n.shell_id } else .{ .kind = .folder },
        // CLSID_NetworkExplorerFolder（shobjidl.h）
        .network => .{ .kind = .shell, .id = icons.namespace.network },
        .linux => .{ .kind = .shell, .id = wsl.shell_id },
        .distro => .{ .kind = .folder },
        .recent => .{ .kind = .shell, .id = icons.namespace.home, .fallback_path = n.icon_path },
        .gallery => .{ .kind = .shell, .id = icons.namespace.gallery, .fallback_path = n.icon_path },
        .libraries => .{ .kind = .shell, .id = icons.namespace.libraries, .fallback_path = n.icon_path },
        .library => blk: {
            const cut = std.mem.lastIndexOfScalar(u16, n.icon_path, '\\') orelse break :blk .{ .kind = .folder };
            break :blk .{ .kind = .file, .dir = n.icon_path[0..cut], .id = n.icon_path[cut + 1 ..] };
        },
        .known, .pinned, .profile, .folder => blk: {
            if (n.kind == .folder and !n.custom_folder_icon) break :blk .{ .kind = .folder };
            const cut = std.mem.lastIndexOfScalar(u16, n.path, '\\') orelse break :blk .{ .kind = .folder };
            break :blk .{ .kind = .file, .dir = n.path[0..cut], .id = n.path[cut + 1 ..], .attrs = win32.FILE_ATTRIBUTE_DIRECTORY };
        },
        else => .{ .kind = .folder },
    };
}
