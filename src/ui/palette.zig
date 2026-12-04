//! 命令面板（Ctrl+Shift+P）：输入几个字找到任何命令并执行，不用记快捷键、不用翻菜单。
//!
//! 匹配和搜索框同一套规则（core.search.Matcher）：不分大小写、多个词都要出现、汉字命令也能用
//! 拼音或拼音首字母找（`xjwjj` → 新建文件夹），每条命令另有英文别名（`new folder`）。
//! ↑ ↓ 选择，Enter 执行，Esc 或点到外面关闭；也可以直接点某一行。

const std = @import("std");
const core = @import("core");
const i18n = core.i18n;
const win32 = @import("../platform/win/win32.zig");
const d2d = @import("../platform/win/d2d.zig");
const App = @import("App.zig");

const L = std.unicode.utf8ToUtf16LeStringLiteral;

pub const Cmd = enum {
    new_folder,
    new_tab,
    close_tab,
    refresh,
    select_all,
    select_none,
    invert_selection,
    copy,
    cut,
    paste,
    copy_path,
    rename,
    recycle,
    delete_permanently,
    properties,
    undo,
    redo,
    back,
    forward,
    up,
    address,
    search,
    split,
    preview,
    details_pane,
    view_details,
    view_medium,
    view_large,
    view_xlarge,
    view_small,
    view_tiles,
    view_content,
    view_list,
    recycle_bin,
    home,
    recent,
    empty_bin,
    terminal,
    new_window,
    extract_all,
    toggle_hidden,
    toggle_protected,
    toggle_ext,
    toggle_folder_sizes,
    folder_options,
    expand_nav,
    toggle_nav_expand,
    toggle_nav_all,
    toggle_check_boxes,
    toggle_comp_color,
    sort_name,
    sort_modified,
    sort_type,
    sort_size,
    sort_created,
    sort_accessed,
    sort_attributes,
    sort_dimensions,
    sort_rating,
    sort_duration,
    group_none,
    group_name,
    group_modified,
    group_type,
    group_size,
    group_created,
    group_accessed,
    group_dimensions,
    group_duration,
    group_authors,
    group_rating,
    choose_columns,
    fullscreen,
    fit_columns,
    map_drive,
    disconnect_drive,
    theme_system,
    theme_light,
    theme_dark,
    theme_black,
    theme_warm,
    accent_system,
    accent_zfe,
    lang_system,
    lang_chinese,
    lang_english,
    copy_to_other,
    move_to_other,
    compare_panes,
    compress_zip,
    compress_tar,
    compress_tar_gz,
    compress_7z,
    new_library,
    gallery,
    clear_search_history,
    manage_library,
    pin_quick,
    unpin_quick,
    default_fm_on,
    default_fm_off,
};

const Info = struct { label: []const u16, keys: []const u16, alias: []const u16 };

/// 每条命令的名字、快捷键和英文别名（编译期生成 UTF-16）。
pub fn info(c: Cmd) Info {
    @setEvalBranchQuota(20_000);
    return switch (c) {
        .new_folder => .{ .label = i18n.T("新建文件夹"), .keys = L("Ctrl+Shift+N"), .alias = L("new folder mkdir") },
        .new_tab => .{ .label = i18n.T("新建标签页"), .keys = L("Ctrl+T"), .alias = L("new tab") },
        .close_tab => .{ .label = i18n.T("关闭标签页"), .keys = L("Ctrl+W"), .alias = L("close tab") },
        .refresh => .{ .label = i18n.T("刷新"), .keys = L("F5"), .alias = L("refresh reload") },
        .select_all => .{ .label = i18n.T("全选"), .keys = L("Ctrl+A"), .alias = L("select all") },
        .select_none => .{ .label = i18n.T("全部取消"), .keys = L(""), .alias = L("select none deselect clear selection") },
        .invert_selection => .{ .label = i18n.T("反向选择"), .keys = L(""), .alias = L("invert selection") },
        .copy => .{ .label = i18n.T("复制"), .keys = L("Ctrl+C"), .alias = L("copy") },
        .cut => .{ .label = i18n.T("剪切"), .keys = L("Ctrl+X"), .alias = L("cut") },
        .paste => .{ .label = i18n.T("粘贴"), .keys = L("Ctrl+V"), .alias = L("paste") },
        .copy_path => .{ .label = i18n.T("复制路径"), .keys = L("Ctrl+Shift+C"), .alias = L("copy as path") },
        .rename => .{ .label = i18n.T("重命名"), .keys = L("F2"), .alias = L("rename") },
        .recycle => .{ .label = i18n.T("删除到回收站"), .keys = L("Delete"), .alias = L("delete recycle") },
        .delete_permanently => .{ .label = i18n.T("永久删除"), .keys = L("Shift+Delete"), .alias = L("delete permanently") },
        .properties => .{ .label = i18n.T("属性"), .keys = L("Alt+Enter"), .alias = L("properties") },
        .undo => .{ .label = i18n.T("撤销"), .keys = L("Ctrl+Z"), .alias = L("undo") },
        .redo => .{ .label = i18n.T("重做"), .keys = L("Ctrl+Y"), .alias = L("redo") },
        .back => .{ .label = i18n.T("后退"), .keys = L("Alt+←"), .alias = L("back") },
        .forward => .{ .label = i18n.T("前进"), .keys = L("Alt+→"), .alias = L("forward") },
        .up => .{ .label = i18n.T("上一级"), .keys = L("Alt+↑"), .alias = L("up parent") },
        .address => .{ .label = i18n.T("编辑地址"), .keys = L("Ctrl+L"), .alias = L("address go to path") },
        .search => .{ .label = i18n.T("搜索"), .keys = L("Ctrl+F"), .alias = L("search find") },
        .split => .{ .label = i18n.T("双栏开关"), .keys = L("Ctrl+\\"), .alias = L("split dual pane") },
        .preview => .{ .label = i18n.T("预览窗格开关"), .keys = L("Alt+P"), .alias = L("preview pane") },
        .details_pane => .{ .label = i18n.T("详细信息窗格开关"), .keys = L("Alt+Shift+P"), .alias = L("details pane properties") },
        .view_details => .{ .label = i18n.T("视图：详细信息"), .keys = L("Ctrl+Shift+6"), .alias = L("view details") },
        .view_medium => .{ .label = i18n.T("视图：中等图标"), .keys = L("Ctrl+Shift+3"), .alias = L("view medium icons") },
        .view_large => .{ .label = i18n.T("视图：大图标"), .keys = L("Ctrl+Shift+2"), .alias = L("view large icons") },
        .view_xlarge => .{ .label = i18n.T("视图：超大图标"), .keys = L("Ctrl+Shift+1"), .alias = L("view extra large icons") },
        .view_small => .{ .label = i18n.T("视图：小图标"), .keys = L("Ctrl+Shift+4"), .alias = L("view small icons") },
        .view_tiles => .{ .label = i18n.T("视图：平铺"), .keys = L("Ctrl+Shift+7"), .alias = L("view tiles") },
        .view_content => .{ .label = i18n.T("视图：内容"), .keys = L("Ctrl+Shift+8"), .alias = L("view content") },
        .view_list => .{ .label = i18n.T("视图：列表"), .keys = L("Ctrl+Shift+5"), .alias = L("view list") },
        .recycle_bin => .{ .label = i18n.T("打开回收站"), .keys = L(""), .alias = L("recycle bin trash") },
        .home => .{ .label = i18n.T("打开主文件夹"), .keys = L(""), .alias = L("home quick access") },
        .recent => .{ .label = i18n.T("打开最近使用的文件"), .keys = L(""), .alias = L("recent files") },
        .empty_bin => .{ .label = i18n.T("清空回收站"), .keys = L(""), .alias = L("empty recycle bin trash") },
        .terminal => .{ .label = i18n.T("在终端中打开"), .keys = L(""), .alias = L("open in terminal powershell cmd") },
        .new_window => .{ .label = i18n.T("新建窗口"), .keys = L("Ctrl+N"), .alias = L("new window") },
        .default_fm_on => .{ .label = i18n.T("设为默认文件管理器（Win+E、打开文件夹）"), .keys = L(""), .alias = L("set as default file manager explorer replacement win+e 默认 资源管理器 替代") },
        .default_fm_off => .{ .label = i18n.T("恢复资源管理器为默认文件管理器"), .keys = L(""), .alias = L("restore windows explorer default file manager win+e 默认 资源管理器") },
        .extract_all => .{ .label = i18n.T("全部解压"), .keys = L(""), .alias = L("extract all unzip") },
        .toggle_hidden => .{ .label = i18n.T("显示/隐藏：隐藏的项目"), .keys = L("Ctrl+H"), .alias = L("show hidden items files") },
        .toggle_protected => .{ .label = i18n.T("显示/隐藏：受保护的操作系统文件"), .keys = L(""), .alias = L("show protected operating system files super hidden") },
        .toggle_ext => .{ .label = i18n.T("显示/隐藏：文件扩展名"), .keys = L(""), .alias = L("show file name extensions") },
        .folder_options => .{ .label = i18n.T("文件夹选项"), .keys = L(""), .alias = L("folder options settings preferences single click 设置 单击打开") },
        .toggle_folder_sizes => .{ .label = i18n.T("显示/隐藏：文件夹大小"), .keys = L(""), .alias = L("show folder sizes") },
        .expand_nav => .{ .label = i18n.T("导航窗格：展开到当前文件夹"), .keys = L("Ctrl+Shift+E"), .alias = L("expand to current folder navigation pane") },
        .toggle_nav_all => .{ .label = i18n.T("导航窗格：显示所有文件夹（开 / 关）"), .keys = L(""), .alias = L("show all folders navigation pane") },
        .toggle_nav_expand => .{ .label = i18n.T("导航窗格：总是展开到打开的文件夹（开 / 关）"), .keys = L(""), .alias = L("expand to open folder automatically navigation pane") },
        .toggle_check_boxes => .{ .label = i18n.T("显示/隐藏：项目复选框"), .keys = L(""), .alias = L("item check boxes checkbox") },
        .toggle_comp_color => .{ .label = i18n.T("用彩色显示加密或压缩的 NTFS 文件"), .keys = L(""), .alias = L("show encrypted compressed ntfs files in color") },
        .sort_name => .{ .label = i18n.T("按名称排序"), .keys = L(""), .alias = L("sort by name") },
        .sort_modified => .{ .label = i18n.T("按修改日期排序"), .keys = L(""), .alias = L("sort by date modified") },
        .sort_type => .{ .label = i18n.T("按类型排序"), .keys = L(""), .alias = L("sort by type") },
        .sort_size => .{ .label = i18n.T("按大小排序"), .keys = L(""), .alias = L("sort by size") },
        .sort_created => .{ .label = i18n.T("按创建日期排序"), .keys = L(""), .alias = L("sort by date created") },
        .sort_accessed => .{ .label = i18n.T("按访问日期排序"), .keys = L(""), .alias = L("sort by date accessed") },
        .sort_attributes => .{ .label = i18n.T("按属性排序"), .keys = L(""), .alias = L("sort by attributes") },
        .sort_dimensions => .{ .label = i18n.T("按尺寸排序"), .keys = L(""), .alias = L("sort by dimensions") },
        .sort_rating => .{ .label = i18n.T("按分级排序"), .keys = L(""), .alias = L("sort by rating stars") },
        .sort_duration => .{ .label = i18n.T("按时长排序"), .keys = L(""), .alias = L("sort by length duration") },
        .group_none => .{ .label = i18n.T("分组依据：（无）"), .keys = L(""), .alias = L("group by none ungroup") },
        .group_name => .{ .label = i18n.T("分组依据：名称"), .keys = L(""), .alias = L("group by name") },
        .group_modified => .{ .label = i18n.T("分组依据：修改日期"), .keys = L(""), .alias = L("group by date modified") },
        .group_type => .{ .label = i18n.T("分组依据：类型"), .keys = L(""), .alias = L("group by type") },
        .group_size => .{ .label = i18n.T("分组依据：大小"), .keys = L(""), .alias = L("group by size") },
        .group_created => .{ .label = i18n.T("分组依据：创建日期"), .keys = L(""), .alias = L("group by date created") },
        .group_accessed => .{ .label = i18n.T("分组依据：访问日期"), .keys = L(""), .alias = L("group by date accessed") },
        .group_dimensions => .{ .label = i18n.T("分组依据：尺寸"), .keys = L(""), .alias = L("group by dimensions") },
        .group_duration => .{ .label = i18n.T("分组依据：时长"), .keys = L(""), .alias = L("group by length duration") },
        .group_authors => .{ .label = i18n.T("分组依据：作者"), .keys = L(""), .alias = L("group by authors") },
        .group_rating => .{ .label = i18n.T("分组依据：分级"), .keys = L(""), .alias = L("group by rating stars") },
        .fullscreen => .{ .label = i18n.T("全屏"), .keys = L("F11"), .alias = L("full screen fullscreen") },
        .choose_columns => .{ .label = i18n.T("选择详细信息视图的列"), .keys = L(""), .alias = L("choose columns details add column") },
        .fit_columns => .{ .label = i18n.T("将所有列调整为合适的大小"), .keys = L(""), .alias = L("size all columns to fit autofit width") },
        .map_drive => .{ .label = i18n.T("映射网络驱动器"), .keys = L(""), .alias = L("map network drive net use") },
        .disconnect_drive => .{ .label = i18n.T("断开网络驱动器的连接"), .keys = L(""), .alias = L("disconnect network drive unmap") },
        .theme_system => .{ .label = i18n.T("主题：跟随系统"), .keys = L(""), .alias = L("theme system default") },
        .theme_light => .{ .label = i18n.T("主题：浅色"), .keys = L(""), .alias = L("theme light mode") },
        .theme_dark => .{ .label = i18n.T("主题：深色"), .keys = L(""), .alias = L("theme dark mode") },
        .theme_black => .{ .label = i18n.T("主题：纯黑"), .keys = L(""), .alias = L("theme black oled amoled pure") },
        .theme_warm => .{ .label = i18n.T("主题：暖色（护眼）"), .keys = L(""), .alias = L("theme warm sepia eye care huyan") },
        .accent_system => .{ .label = i18n.T("强调色：跟随系统"), .keys = L(""), .alias = L("accent color system windows") },
        .accent_zfe => .{ .label = i18n.T("强调色：zfe 蓝色"), .keys = L(""), .alias = L("accent color blue default") },
        .lang_system => .{ .label = i18n.T("语言：跟随系统"), .keys = L(""), .alias = L("language system default 语言 yuyan") },
        .lang_chinese => .{ .label = i18n.T("语言：中文"), .keys = L(""), .alias = L("language chinese 中文 zhongwen yuyan") },
        .lang_english => .{ .label = i18n.T("语言：English"), .keys = L(""), .alias = L("language english 英文 英语 yingwen yuyan") },
        .copy_to_other => .{ .label = i18n.T("复制到另一栏"), .keys = L("Shift+F5"), .alias = L("copy to other pane") },
        .move_to_other => .{ .label = i18n.T("移动到另一栏"), .keys = L("Shift+F6"), .alias = L("move to other pane") },
        .compress_zip => .{ .label = i18n.T("压缩为 ZIP 文件"), .keys = L(""), .alias = L("compress zip archive send to compressed folder") },
        .compress_tar => .{ .label = i18n.T("压缩为 TAR 文件"), .keys = L(""), .alias = L("compress tar archive") },
        .compress_tar_gz => .{ .label = i18n.T("压缩为 TAR.GZ 文件"), .keys = L(""), .alias = L("compress tar gz tgz gzip archive") },
        .compress_7z => .{ .label = i18n.T("压缩为 7z 文件"), .keys = L(""), .alias = L("compress 7z 7zip lzma archive") },
        .clear_search_history => .{ .label = i18n.T("清除搜索历史"), .keys = L(""), .alias = L("clear search history") },
        .gallery => .{ .label = i18n.T("打开图库"), .keys = L(""), .alias = L("gallery photos pictures") },
        .new_library => .{ .label = i18n.T("新建库"), .keys = L(""), .alias = L("new library") },
        .manage_library => .{ .label = i18n.T("管理库"), .keys = L(""), .alias = L("manage library locations") },
        .pin_quick => .{ .label = i18n.T("固定到快速访问 / 添加到收藏夹"), .keys = L(""), .alias = L("pin to quick access home add to favorites bookmark 收藏") },
        .unpin_quick => .{ .label = i18n.T("从快速访问取消固定 / 从收藏夹中删除"), .keys = L(""), .alias = L("unpin from quick access home remove from favorites bookmark 收藏") },
        .compare_panes => .{ .label = i18n.T("比较两栏"), .keys = L(""), .alias = L("compare folders diff sync") },
    };
}

const all = std.enums.values(Cmd);

pub const State = struct {
    open: bool = false,
    shown: [all.len]Cmd = undefined,
    n: usize = 0,
    sel: usize = 0,
};

/// 按输入过滤（空输入列出全部）。
pub fn filter(st: *State, gpa: std.mem.Allocator, query: []const u16) void {
    st.n = 0;
    st.sel = 0;
    var m = (core.search.Matcher.init(gpa, query) catch null) orelse {
        for (all) |c| {
            st.shown[st.n] = c;
            st.n += 1;
        }
        return;
    };
    defer m.deinit(gpa);
    for (all) |c| {
        const i = info(c);
        if (m.matches(i.label) or m.matches(i.alias)) {
            st.shown[st.n] = c;
            st.n += 1;
        }
    }
}

// ---------------------------------------------------------------- 几何

const row_h: f32 = 32;
const max_rows = 10;
const box_h: f32 = 34;
const margin: f32 = 8;

fn panel(self: *const App) d2d.RectF {
    const w = @min(560, self.width - 32);
    const left = (self.width - w) / 2;
    const rows: f32 = @floatFromInt(@max(1, @min(self.palette.n, max_rows)));
    return .{ .left = left, .top = 44, .right = left + w, .bottom = 44 + margin + box_h + margin + rows * row_h + margin };
}

fn editRect(self: *const App) d2d.RectF {
    const r = panel(self);
    return .{ .left = r.left + margin + 6, .top = r.top + margin + 7, .right = r.right - margin - 6, .bottom = r.top + margin + box_h - 7 };
}

fn firstRowTop(self: *const App) f32 {
    return panel(self).top + margin + box_h + margin;
}

/// 列表滚动：选中项总在可见范围内
fn scrollStart(st: *const State) usize {
    return if (st.sel >= max_rows) st.sel + 1 - max_rows else 0;
}

// ---------------------------------------------------------------- 开关

pub fn openPalette(self: *App) void {
    self.endRename(true);
    filter(&self.palette, self.gpa, &.{});
    self.palette.open = true;
    const edit = self.createEdit(&.{}, editRect(self), 200, false) orelse {
        self.palette.open = false;
        return;
    };
    _ = edit;
    self.edit_kind = .palette;
    self.invalidate();
}

pub fn onChange(self: *App) void {
    const edit = self.edit orelse return;
    var buf: [256]u16 = undefined;
    const n: usize = @intCast(@max(0, win32.GetWindowTextW(edit, &buf, buf.len)));
    filter(&self.palette, self.gpa, buf[0..n]);
    // 面板高度跟着条数变，编辑框位置不变（顶部对齐）
    self.invalidate();
}

pub fn move(self: *App, delta: i32) void {
    const st = &self.palette;
    if (st.n == 0) return;
    const n: i64 = @intCast(st.n);
    st.sel = @intCast(@mod(@as(i64, @intCast(st.sel)) + delta, n));
    self.invalidate();
}

/// 编辑框结束时调用：Enter 执行选中的命令。
pub fn onEditEnd(self: *App, enter: bool) void {
    const st = &self.palette;
    st.open = false;
    self.invalidate();
    if (enter and st.n > 0) self.runCommand(st.shown[st.sel]);
}

/// 面板开着时的鼠标按下。点在某一行上就执行它；返回 true 表示已经处理。
pub fn onMouseDown(self: *App, x: f32, y: f32) bool {
    const st = &self.palette;
    if (!st.open) return false;
    const r = panel(self);
    const top = firstRowTop(self);
    if (x >= r.left and x < r.right and y >= top) {
        const i: usize = @intFromFloat((y - top) / row_h);
        const idx = scrollStart(st) + i;
        if (i < max_rows and idx < st.n) {
            st.sel = idx;
            self.endRename(false); // 关面板（不执行）
            self.runCommand(st.shown[idx]);
            return true;
        }
    }
    if (x >= r.left and x < r.right and y >= r.top and y < r.bottom) return true; // 点在面板空白处：不关
    return false;
}

// ---------------------------------------------------------------- 绘制

pub fn paint(self: *App, p: App.Painter) void {
    const st = &self.palette;
    if (!st.open) return;
    const pal = self.pal;
    const r = panel(self);
    // 阴影：往外几圈半透明
    var k: f32 = 1;
    while (k <= 6) : (k += 1) {
        const a: f32 = if (pal.dark) 0.10 else 0.035;
        p.fillRound(.{ .left = r.left - k, .top = r.top - k + 2, .right = r.right + k, .bottom = r.bottom + k + 2 }, 8 + k, .{ .r = 0, .g = 0, .b = 0, .a = a });
    }
    p.fillRound(r, 8, pal.toolbar);
    p.strokeRound(App.insetRect(r, 0.5), 8, pal.line, 1);
    const box: d2d.RectF = .{ .left = r.left + margin, .top = r.top + margin, .right = r.right - margin, .bottom = r.top + margin + box_h };
    p.fillRound(box, 4, pal.field);
    p.strokeRound(App.insetRect(box, 0.5), 4, pal.accent, 1);
    const top = firstRowTop(self);
    if (st.n == 0) {
        p.text(i18n.T("没有匹配的命令"), self.gfx.text, .{ .left = r.left + 20, .top = top, .right = r.right - 20, .bottom = top + row_h }, pal.text3);
        return;
    }
    const start = scrollStart(st);
    const end = @min(st.n, start + max_rows);
    for (start..end, 0..) |idx, i| {
        const y = top + @as(f32, @floatFromInt(i)) * row_h;
        const row: d2d.RectF = .{ .left = r.left + margin, .top = y, .right = r.right - margin, .bottom = y + row_h };
        if (idx == st.sel) p.fillRound(row, 4, pal.sel);
        const c = info(st.shown[idx]);
        p.text(c.label, self.gfx.text, .{ .left = row.left + 12, .top = y, .right = row.right - 140, .bottom = y + row_h }, pal.text);
        if (c.keys.len > 0) p.text(c.keys, self.gfx.text_right, .{ .left = row.right - 150, .top = y, .right = row.right - 12, .bottom = y + row_h }, pal.text3);
    }
}

test "filter: 拼音首字母、英文别名、多个词" {
    const gpa = std.testing.allocator;
    var st: State = .{};
    filter(&st, gpa, L("xjwjj"));
    try std.testing.expectEqual(@as(usize, 1), st.n);
    try std.testing.expectEqual(Cmd.new_folder, st.shown[0]);
    filter(&st, gpa, L("new tab"));
    try std.testing.expectEqual(Cmd.new_tab, st.shown[0]);
    filter(&st, gpa, L("回收站"));
    try std.testing.expect(st.n >= 3);
    filter(&st, gpa, &.{});
    try std.testing.expectEqual(all.len, st.n);
}
