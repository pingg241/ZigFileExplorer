//! 主窗口：状态、输入、绘制。
//!
//! 设计要点：
//!   * 虚拟列表：只为屏幕上可见的几十行生成文本和绘制命令，100 万个条目和 100 个条目一样流畅。
//!   * UI 线程不做磁盘 I/O；扫描和首次排序都在后台线程（见 loader.zig）。
//!   * 浏览不经过 Shell 命名空间（IShellFolder / 属性系统 / 图标覆盖层 / 缩略图处理程序），
//!     这些才是系统资源管理器慢的主要原因（实测对比见 src/bench.zig）。
//!   * 只有自己实现不了的才交给 Shell：右键菜单（含第三方扩展）、剪贴板复制/剪切/粘贴、
//!     删除到回收站、属性对话框。它们都走 IContextMenu 动词，和系统资源管理器完全互通。
//!   * 永久删除（Shift+Delete）用自己的多线程 NT 实现（platform/win/fastdelete.zig）。
//!   * 外观按 Windows 11 的样子画：跟随系统深浅色、标题栏与工具栏同色、圆角悬停/选中态、
//!     细滚动条、平滑滚动。全部是 Direct2D 矢量绘制，每帧只有几百个绘制命令。

const std = @import("std");
const core = @import("core");
const i18n = core.i18n;
const win32 = @import("../platform/win/win32.zig");
const d2d = @import("../platform/win/d2d.zig");
const dwrite = @import("../platform/win/dwrite.zig");
const dirscan = @import("../platform/win/dirscan.zig");
const loader_mod = @import("loader.zig");
const theme = @import("theme.zig");
const shell = @import("../platform/win/shell.zig");
const fastdelete = @import("../platform/win/fastdelete.zig");
const fastcopy = @import("../platform/win/fastcopy.zig");
const foldersize = @import("../platform/win/foldersize.zig");
const confirmdlg = @import("confirmdlg.zig");
const transfer = @import("transfer.zig");
const propcols = @import("propcols.zig");
const infotip = @import("infotip.zig");
const colfilter = @import("colfilter.zig");
const watcher_mod = @import("../platform/win/watcher.zig");
const benchmode = @import("../benchmode.zig");
const textcache = @import("../platform/win/textcache.zig");
const addressbar = @import("address.zig");
const uia = @import("uia.zig");
const defaultfm = @import("../platform/win/defaultfm.zig");
const folderscan = @import("folderscan.zig");
const navpane = @import("navpane.zig");
const tabs_mod = @import("tabs.zig");
const icons_mod = @import("icons.zig");
const searchbox = @import("searchbox.zig");
const split_mod = @import("split.zig");
const grid = @import("grid.zig");
const preview_mod = @import("preview.zig");
const detailspane = @import("detailspane.zig");
const undo_mod = @import("undo.zig");
const palette_mod = @import("palette.zig");
const folderopts_mod = @import("folderopts.zig");
const recycle = @import("../platform/win/recycle.zig");
const dragdrop = @import("../platform/win/dragdrop.zig");
const binview = @import("binview.zig");
const netview = @import("netview.zig");
const wsl = @import("../platform/win/wsl.zig");
const zipview = @import("zipview.zig");
const marquee = @import("marquee.zig");
const typename = @import("typename.zig");
const groupview = @import("groupview.zig");
const viewmem = @import("viewmem.zig");
const quickpins = @import("quickpins.zig");
const settings_mod = @import("settings.zig");
const ziparchive = @import("../platform/win/ziparchive.zig");
const columns_mod = @import("columns.zig");
const cloudview = @import("cloudview.zig");
const recentview = @import("recentview.zig");
const libview = @import("libview.zig");
const searchsuggest = @import("searchsuggest.zig");
const galleryview = @import("galleryview.zig");
const networkview = @import("networkview.zig");
const devview = @import("devview.zig");
const sftpview = @import("sftpview.zig");
const history = @import("history.zig");
const libraries = @import("../platform/win/libraries.zig");
const recent_mod = @import("../platform/win/recent.zig");
const cloudroots = @import("../platform/win/cloudroots.zig");
const drivesview = @import("drivesview.zig");
const bgmenu = @import("bgmenu.zig");
const fullscreen = @import("fullscreen.zig");
const cmdbar = @import("cmdbar.zig");

const entries = core.entries;
const Allocator = std.mem.Allocator;
const L = std.unicode.utf8ToUtf16LeStringLiteral;
const ntdll = std.os.windows.ntdll;

const App = @This();

// ---- 布局（DIP，1/96 英寸）
/// 最上面的标签栏
pub const tabs_h: f32 = tabs_mod.height;
pub const toolbar_h: f32 = 48;
/// 标签栏 + 工具栏（地址栏那一行）+ 命令栏，下面是导航窗格和文件列表
pub const chrome_h: f32 = tabs_h + toolbar_h + cmdbar.height;
const header_h: f32 = 32;
const row_h: f32 = 28;
pub const row_height = row_h;
pub const status_h: f32 = 28;

/// 状态栏的高度：“显示状态栏”关掉时是 0（提示改成列表底部浮起的一条）。
pub fn statusH(self: *const App) f32 {
    return if (self.view_opts.status_bar) status_h else 0;
}

/// 状态栏开关这类改变布局的设置：滚动位置重新夹一下再重画。
fn onLayoutChanged(self: *App) void {
    self.clampScroll();
    navpane.clampScroll(self);
    preview_mod.sync(self);
    self.invalidate();
}
const pad: f32 = 12;
const icon_slot: f32 = 28;
/// “项目复选框”打开时名称列前面多出来的一格
pub const check_slot: f32 = 22;
pub const check_size: f32 = 14;
/// 右侧为滚动条保留的宽度（滚动条本身只有 3~7 DIP，悬停时变粗）。
const scroll_area_w: f32 = 14;
pub const btn_size: f32 = 32;
const btn_gap: f32 = 4;
const btn_x0: f32 = 8;
const btn_y: f32 = tabs_h + (toolbar_h - btn_size) / 2;
/// 窗口类名（别的 zfe 窗口按它认出来，拖标签页过去时用）
pub const class_name = L("ZigFileExplorer");
pub const corner: f32 = 4;
/// 平滑滚动的时间常数（秒）：大约 3 倍时间常数后到位。
const scroll_tau: f32 = 0.06;

/// 工具栏按钮。图标字形来自 Segoe Fluent Icons（Win11）/ Segoe MDL2 Assets（Win10），
/// 码位按 MS 文档表格核对：Back E72B、Forward E72A、Up E74A、Refresh E72C。
/// https://learn.microsoft.com/en-us/windows/uwp/style/segoe-ui-symbol-font
pub const Button = enum(u2) {
    back,
    forward,
    up,
    refresh,

    fn glyph(b: Button) u16 {
        return switch (b) {
            .back => 0xE72B,
            .forward => 0xE72A,
            .up => 0xE74A,
            .refresh => 0xE72C,
        };
    }

    pub fn rect(b: Button) d2d.RectF {
        const x = btn_x0 + @as(f32, @floatFromInt(@backingInt(b))) * (btn_size + btn_gap);
        return .{ .left = x, .top = btn_y, .right = x + btn_size, .bottom = btn_y + btn_size };
    }
};
const glyph_chevron_up: u16 = 0xE70E;
const glyph_chevron_down: u16 = 0xE70D;

/// 鼠标下面是什么。悬停效果和点击都从这里派生。
pub const Hit = union(enum) {
    none,
    button: Button,
    /// 命令栏按钮（cmdbar.zig）
    cmd: cmdbar.Item,
    /// 状态栏右端的视图切换：true = 大图标，false = 详细信息
    status_view: bool,
    /// 地址栏空白处（点击进入路径输入）
    address,
    /// 面包屑的第几段 / 段后的箭头 / 最前面的“«”
    crumb: u16,
    crumb_chev: u16,
    crumb_overflow,
    /// 导航窗格：节点 / 节点前的展开箭头 / 空白处 / 右边缘（拖动调整宽度）
    nav_row: u32,
    nav_toggle: u32,
    nav_blank,
    nav_scrollbar,
    splitter,
    /// 标签栏：标签页 / 它的关闭按钮 / “+”
    tab: u16,
    tab_close: u16,
    tab_new,
    /// 搜索框 / 它的清除按钮
    search_box,
    search_clear,
    /// 双栏：工具栏开关 / 两栏之间的分隔条 / 另一栏的任何地方（点一下先切过去）
    split_toggle,
    pane_split,
    pane_other,
    /// 预览窗格：工具栏开关 / 左边缘（拖动调整宽度）/ 窗格里面
    preview_toggle,
    preview_split,
    preview,
    /// 列标题：0 = 名称，i + 1 = 第 i 列（见 columns.zig）
    header: u8,
    /// 列标题里第 b 列左边的分隔线（拖动调宽，双击调到合适宽度）
    header_split: u8,
    /// 列标题右边的筛选下拉箭头（同 header 编号）
    header_drop: u8,
    row: u32,
    /// 分组时的组标题（第几组）
    group: u32,
    scrollbar,
    list_blank,
};

pub const EditKind = enum { rename, address, search, palette, prop };

pub const Status = union(enum) {
    idle,
    loading,
    ok: struct { elapsed_ns: u64, sort_ns: u64 = 0 },
    failed: dirscan.Error,
};

gpa: Allocator,
hwnd: win32.HWND = undefined,
gfx: Gfx = undefined,
/// 当前栏的后台扫描（指针：双栏时和另一栏交换，扫描线程持有的地址不变）
loader: *loader_mod.Loader = undefined,
/// 系统图标缓存（后台线程取图标）
icons: icons_mod.Cache = .{ .gpa = undefined },
/// 图标视图用的大图标和缩略图（独立的缓存和后台线程，尺寸跟着视图变）
icons_big: icons_mod.Cache = .{ .gpa = undefined },
pal: *const theme.Palette = &theme.light,
/// 当前配色（主题加上强调色），`pal` 指向它
pal_buf: theme.Palette = theme.light,
system_accent: bool = true,

/// 当前目录（规范化 Win32 路径）。空 = “此电脑”（驱动器列表）。
path: std.ArrayList(u16) = .empty,
back: std.ArrayList([]u16) = .empty,
forward: std.ArrayList([]u16) = .empty,

list: entries.List = .{},
sort_key: entries.SortKey = .name,
sort_dir: entries.Direction = .asc,
/// 详细信息 / 中等 / 大 / 超大图标（见 grid.zig）
view: grid.View = .details,
/// 键盘焦点所在的“显示行”。
focus: ?u32 = null,
/// Shift 范围选择的起点（显示行）。
anchor: ?u32 = null,
/// 选中的条目，按“条目下标”记录，所以重新排序不影响选择。
selected: std.DynamicBitSetUnmanaged = .{},
/// 加载完成后要聚焦并选中的名字（返回上一级时选中刚离开的文件夹，和资源管理器一致）。
select_after_load: std.ArrayList(u16) = .empty,
/// 静默刷新（目录变化、删除、重命名之后）要恢复的选中项和滚动位置。
keep_selected: std.ArrayList([]u16) = .empty,
keep_scroll: ?f32 = null,
/// 加载完成后对焦点项进入重命名（新建文件夹之后）。
rename_after_load: bool = false,
/// 加载完成后保证焦点项露出来（删除之后：滚动位置不动，焦点落在被删项后面那一项）。
reveal_after_load: bool = false,
/// 永久删除在后台线程做：开始时记下删完以后该聚焦的那一项（按名字），做完刷新时用。
after_delete: std.ArrayList(u16) = .empty,

watcher: ?*watcher_mod.Watcher = null,
/// 每次换目录加一；旧目录监视线程发来的过期消息据此丢弃。
watch_tag: usize = 0,
/// 这一栏有一次防抖中的刷新（切换当前栏时要跟着栏走，见 split.focusOther）
refresh_pending: bool = false,
/// 右键菜单弹出期间，把子菜单绘制消息转给 Shell 扩展。
menu_handler: shell.IContextMenu.Handler = .{},
/// 空白处菜单里“新建”子菜单的消息转发（bgmenu.zig）
menu_handler_new: shell.IContextMenu.Handler = .{},
/// 原地重命名用的原生编辑框（输入法、剪贴板、撤销都由系统提供）。
edit: ?win32.HWND = null,
edit_old_proc: isize = 0,
edit_font: ?win32.HFONT = null,
edit_brush: ?win32.HBRUSH = null,
edit_brush_color: u32 = 0,
edit_name: std.ArrayList(u16) = .empty,
/// 批量重命名：选中多项时按 F2，除了正在编辑的那个以外的其他选中项（列表里的名字）
rename_batch: std.ArrayList([]u16) = .empty,
/// 编辑框是在重命名还是在输入地址
edit_kind: EditKind = .rename,
/// 详细信息窗格里正在改的属性，和可以点的几行的位置（detailspane.zig）
prop_editing: ?detailspane.Editing = null,
dp_hits: detailspane.Hits = .{},
palette: palette_mod.State = .{},
folderopts: folderopts_mod.State = .{},
/// 搜索框下面的历史 / 建议
suggest: searchsuggest.State = .{},
/// 图库（后台在找图片和视频）
gallery: galleryview.State = .{},
/// 地址栏面包屑（见 address.zig），换目录时重建
crumbs: std.ArrayList(addressbar.Crumb) = .empty,
/// 正在显示子文件夹菜单的那一段（菜单弹出期间保持高亮）
menu_crumb: ?u16 = null,
menu_crumb_job: ?u64 = null,
/// 左侧导航窗格（见 navpane.zig）
nav: navpane.Pane = .{},
/// 标签页（见 tabs.zig）：当前标签页的状态就是上面那些字段
tabs: tabs_mod.Tabs = .{},
/// 搜索框（见 searchbox.zig）
search: searchbox.State = .{},
/// 撤销 / 重做（undo.zig）
undo: undo_mod.Stack = .{},
/// 双栏（见 split.zig）
split: split_mod.Split = .{},
preview: preview_mod.Preview = .{},
/// 正在后台进行的永久删除。
del_jobs: std.ArrayList(*DeleteJob) = .empty,
/// `--bench startup`：第一帧和第一次完整列出文件夹后记录时间并退出
bench: ?*benchmode.Startup = null,
/// 文字排版缓存（Painter.text 用）
text_cache: textcache.Cache = .{},
copy_jobs: std.ArrayList(*CopyJob) = .empty,
/// 操作结果提示（显示在状态栏，换目录时清除）。
notice: std.ArrayList(u16) = .empty,
notice_is_error: bool = false,
/// 当前显示的滚动位置和目标位置（滚轮平滑滚动时两者不同）。
scroll: f32 = 0,
scroll_target: f32 = 0,
last_frame_qpc: i64 = 0,
status: Status = .idle,

dpi: f32 = 96,
/// 窗口自己的图标（大、小），按所在显示器的 DPI 取；换 DPI 时重取
app_icons: [2]?win32.HICON = .{ null, null },
width: f32 = 0,
height: f32 = 0,
focused: bool = true,

mouse_x: f32 = -1,
mouse_y: f32 = -1,
mouse_in: bool = false,
/// 复制 / 移动的冲突对话框（开着时窗口其余部分不接受输入）
xfer: transfer.State = .{},
/// Shell 属性列的缓存和后台线程
props: propcols.State = .{},
/// 列标题的筛选下拉勾上的组
col_filter: colfilter.State = .{},
tip: infotip.State = .{},
last_hit: Hit = .none,
/// 拖动经过时要高亮的放置目标（OLE 拖动循环里收不到 WM_MOUSEMOVE，悬停效果靠它）
drop_hit: Hit = .none,
/// 鼠标在哪个按钮上按下（松开时还在同一个按钮上才算点击，和系统按钮一致）。
pressed: ?Button = null,
/// 拖动滚动条时，鼠标相对滑块顶部的偏移。
drag_grab: ?f32 = null,
/// 在行上按下左键：移动超过系统拖动阈值就开始拖出（DIP）
drag_arm: ?struct { x: f32, y: f32, right: bool = false } = null,
/// 框选（在列表空白处按住拖动）
band: marquee.State = .{},
/// “类型”列：每种扩展名问一次系统
type_names: typename.Cache = .{},
/// 按下的是已选中的行（不带 Ctrl/Shift）：可能要拖动整组，松开时才改成只选它（资源管理器的行为）
click_pending: ?u32 = null,
/// 单击打开模式：在这一行按下了，松开时还在这一行（没拖出去）就打开它
open_pending: ?u32 = null,
/// 正在把自己的选中项拖出去（拖回自己身上时不能放到这些项和当前文件夹里）
dragging_out: bool = false,
/// 窗口的放置目标（拖入）
drop_target: ?*dragdrop.Target = null,
/// 回收站视图里每个条目在回收站里的位置（下标同列表条目），见 binview.zig
bin_items: binview.Items = .empty,
/// 便携设备（手机、相机）里的当前文件夹（devview.zig），跟着标签页走
dev: devview.State = .{},
/// “最近使用的文件”视图的条目（recentview.zig），下标和列表条目一一对应
recent: ?recent_mod.Items = null,
/// 主文件夹里前面几项是快速访问的文件夹，再后面几项是收藏的文件（recentview.zig）
home_quick: u32 = 0,
home_fav: u32 = 0,
/// 快速访问里的文件夹和收藏的文件（quickpins.zig 读完存一份，主文件夹用）
quick_paths: std.ArrayList([]u16) = .empty,
fav_paths: std.ArrayList([]u16) = .empty,
/// “网络”视图里各项的类别和设备网页（networkview.zig）
net_info: std.ArrayList(networkview.Info) = .empty,
/// 所有的库（libraries.zig，启动时读一次；导航窗格和库视图共用）
libs: libraries.Libs = .{ .arena = .init(std.heap.page_allocator) },
/// 当前打开的压缩包（zipview.zig）
zip: ?*ziparchive.Archive = null,
/// 哪些子文件夹的大小已经算好（在 list 的 size 列里；跟着标签页走）
dir_known: std.DynamicBitSetUnmanaged = .{},
/// “大小”列显示文件夹大小（只在本机固定磁盘上算）
folder_sizes: bool = true,
/// 分组依据和分好的组（groupview.zig；跟着标签页走）
group_by: core.groups.Key = .none,
/// 详细信息视图的列（两栏共用，存在注册表里）
columns: columns_mod.Set = .default,
/// “状态”列是进云盘时自动加上的（不存、离开云盘时去掉）
auto_status: bool = false,
/// 导航窗格里的云盘（OneDrive 等），启动时从注册表读一次
cloud: cloudroots.Roots = .{},
/// 正在拖动列标题的分隔线：第几条、按下时的 x、各列原来的宽度、名称列还能让出多少
col_drag: ?struct { b: u8, x0: f32, w0: [columns_mod.max]f32, room: f32 } = null,
groups: std.ArrayList(core.groups.Group) = .empty,
zip_open_ns: u64 = 0,
/// 和资源管理器共用的显示设置（隐藏项、扩展名），见 settings.zig
view_opts: settings_mod.Shell = .{},
ext_cache: settings_mod.ExtCache = .{},
theme_mode: settings_mod.ThemeMode = .system,
/// 窗口后面铺着 Mica（theme.micaWanted），标签栏画成透明
mica: bool = false,
/// 系统标题栏按钮（最小化 / 最大化 / 关闭）占的宽度（DIP），标签页不画到它们下面
caption_w: f32 = 138,
/// 自己处理的标题栏按钮按下时是哪个（HTMINBUTTON / HTMAXBUTTON / HTCLOSE；0 = 没有）
nc_pressed: win32.LRESULT = 0,
/// 用过键盘（还没再点鼠标）：这时才画焦点框，和资源管理器一样
kb_cues: bool = false,

typeahead: [64]u16 = undefined,
typeahead_len: usize = 0,
typeahead_time: u32 = 0,
/// 空格开 / 关了快速预览，跟着来的 WM_CHAR 空格丢掉
eat_space: bool = false,

/// `start_path` 为 null（没给命令行参数）时按 LaunchTo 打开主文件夹 / 此电脑 / 下载。
pub fn create(gpa: Allocator, start_path_in: ?[]const u16, bench: ?*benchmode.Startup) !*App {
    const self = try gpa.create(App);
    errdefer gpa.destroy(self);
    self.* = .{ .gpa = gpa, .bench = bench };
    self.theme_mode = settings_mod.readTheme();
    self.system_accent = settings_mod.readSystemAccent();
    self.initPalette();
    self.folder_sizes = settings_mod.readFolderSizes();
    self.columns = columns_mod.load();
    self.view_opts = settings_mod.readShell();
    entries.setVisibility(self.view_opts.visibility());
    preview_mod.use_handlers.store(self.view_opts.preview_handlers, .monotonic);
    var dl_buf: [core.path.max_len]u16 = undefined;
    const start_path: []const u16 = start_path_in orelse switch (self.view_opts.launch_to) {
        .this_pc => &.{},
        .downloads => libraries.knownFolder(&win32.FOLDERID_Downloads, &dl_buf) orelse recentview.home_path,
        .home, .onedrive => recentview.home_path,
    };
    benchmode.phase("settings");
    self.gfx = try Gfx.init();
    errdefer self.gfx.deinit();
    benchmode.phase("gfx");
    try self.nav.init(gpa);
    self.cloud = cloudroots.list(gpa) catch .{};
    {
        var rb: [core.path.max_len]u16 = undefined;
        var pb: [core.path.max_len]u16 = undefined;
        self.nav.setTop(gpa, recent_mod.recentFolder(&rb) orelse &.{}, libraries.picturesFolder(&pb) orelse &.{}, self.cloud.items);
    }
    self.libs = libraries.list(gpa, true) catch .{ .arena = .init(gpa) };
    self.nav.setLibraries(gpa, &self.libs);
    self.nav.addNetwork(gpa);
    self.nav.refreshLinux(gpa);
    self.nav.setShowAll(gpa, self.view_opts.nav_all);
    self.nav.hide_empty = self.view_opts.hide_empty_drives;
    try self.tabs.init(gpa);
    benchmode.phase("navpane");

    const hinst: win32.HINSTANCE = @ptrCast(win32.GetModuleHandleW(null) orelse return error.NoModule);
    const wc: win32.WNDCLASSEXW = .{
        .style = win32.CS_HREDRAW | win32.CS_VREDRAW | win32.CS_DBLCLKS,
        .lpfnWndProc = wndProc,
        .hInstance = hinst,
        .hCursor = win32.LoadCursorW(null, win32.IDC_ARROW),
        .hIcon = win32.appIcon(hinst, win32.SM_CXICON, win32.GetDpiForSystem()),
        .hIconSm = win32.appIcon(hinst, win32.SM_CXSMICON, win32.GetDpiForSystem()),
        .lpszClassName = class_name,
    };
    if (win32.RegisterClassExW(&wc) == 0) return error.RegisterClassFailed;

    // WM_NCCREATE 里会把 self 存进 GWLP_USERDATA，并设置 self.hwnd。
    _ = win32.CreateWindowExW(
        0,
        class_name,
        L("zfe"),
        win32.WS_OVERLAPPEDWINDOW | win32.WS_CLIPCHILDREN, // 重命名编辑框不被 Direct2D 盖住
        win32.CW_USEDEFAULT,
        win32.CW_USEDEFAULT,
        1100,
        720,
        null,
        null,
        hinst,
        self,
    ) orelse return error.CreateWindowFailed;
    benchmode.phase("window");

    self.mica = theme.micaWanted();
    // 标签栏总是透明（露出标题栏颜色或 Mica，以及 DWM 画的标题栏按钮），所以渲染目标总带 alpha
    self.gfx.alpha = true;
    self.dpi = @floatFromInt(win32.GetDpiForWindow(self.hwnd));
    if (self.dpi == 0) self.dpi = 96;
    theme.applyToWindow(self.hwnd, self.pal, self.mica, self.frameTopPx()); // 在显示之前设置，避免标题栏先白后黑
    // 正常方式启动时：先把窗口“隐身”（DWMWA_CLOAK）显示出来，不激活，再去建图标列表、开始列文件夹；
    // 画完第一帧再现身、再激活。CI 上量出来，从 ShowWindow 到第一帧能提交，系统那边（DWM 准备窗口、
    // 激活时设焦点和输入法、重画标题栏）要将近 100 ms，不管中间我们做了什么；提前显示，这段就和我们自己的初始化重叠了。
    // 隐身的窗口 DWM 不画，所以不会先闪一下空白窗口。快捷方式设了最大化 / 最小化启动就照原来，最后一步显示。
    const quiet = normalShow();
    if (quiet) {
        setCloak(self.hwnd, true);
        self.fitToWorkArea();
        self.syncClientSize();
        self.showFrame(win32.SW_SHOWNA);
    }
    self.loader = try gpa.create(loader_mod.Loader);
    self.loader.* = .{ .gpa = gpa, .hwnd = self.hwnd };
    // 用系统图像列表的程序启动时要调 FileIconInit（不然第三方覆盖图标进不了本进程的图像列表）
    _ = @import("../platform/win/overlays.zig").fileIconInit(true);
    self.icons.init(gpa, self.hwnd);
    self.icons.setScale(self.dpi / 96.0);
    self.icons_big.init(gpa, self.hwnd);
    self.icons_big.setSize(grid.cell(.medium).icon, self.dpi / 96.0);
    benchmode.phase("icons");
    if (!quiet) {
        self.fitToWorkArea();
        self.syncClientSize();
    }
    self.nav.scans = folderscan.Mailbox.create(gpa, self.hwnd) catch null;
    errdefer self.nav.stopScans();
    try self.navigate(start_path, .no_history);
    benchmode.phase("navigate");
    self.drop_target = dragdrop.Target.register(gpa, self.hwnd, .{ .ctx = self, .resolve = resolveDrop, .done = dropDone });
    benchmode.phase("droptarget");
    if (!quiet) self.showFrame(win32.SW_SHOWDEFAULT);
    _ = win32.UpdateWindow(self.hwnd); // 立即画第一帧，避免先闪一下空白窗口
    benchmode.phase("first_paint");
    if (quiet) {
        setCloak(self.hwnd, false);
        benchmode.phase("uncloak");
        _ = win32.ShowWindow(self.hwnd, win32.SW_SHOW);
        // 一步显示时系统给启动的程序的第一个窗口前台权限；分两步时第二步也要真的到前台
        if (win32.GetForegroundWindow() != self.hwnd) _ = win32.SetForegroundWindow(self.hwnd);
        benchmode.phase("activate");
    }
    @import("../platform/win/gpuwarm.zig").done();
    quickpins.refresh(self, true);
    return self;
}

/// 让 WM_NCCALCSIZE 生效再显示窗口。
fn showFrame(self: *App, cmd: i32) void {
    // 让 WM_NCCALCSIZE 立刻生效（文档：处理结果要到客户区需要重算大小时才看得到）
    _ = win32.SetWindowPos(self.hwnd, null, 0, 0, 0, 0, win32.SWP_NOMOVE | win32.SWP_NOSIZE | win32.SWP_NOZORDER | win32.SWP_NOACTIVATE | win32.SWP_FRAMECHANGED);
    benchmode.phase("framechanged");
    _ = win32.ShowWindow(self.hwnd, cmd);
    benchmode.phase("show");
}

/// DWMWA_CLOAK（dwmapi.h 里是 13）：隐身的窗口照样有大小、收消息、能画，只是 DWM 不把它合成到屏幕上。
fn setCloak(hwnd: win32.HWND, on: bool) void {
    const v: win32.BOOL = if (on) .TRUE else .FALSE;
    _ = win32.DwmSetWindowAttribute(hwnd, 13, &v, @sizeOf(win32.BOOL));
}

/// 启动方式是普通显示（没指定，或指定的是正常 / 还原 / 默认）。
fn normalShow() bool {
    var si: std.os.windows.STARTUPINFOW = undefined;
    si.cb = @sizeOf(std.os.windows.STARTUPINFOW);
    win32.GetStartupInfoW(&si);
    if (si.dwFlags & win32.STARTF_USESHOWWINDOW == 0) return true;
    return switch (si.wShowWindow) {
        win32.SW_SHOWNORMAL, win32.SW_SHOW, win32.SW_RESTORE, win32.SW_SHOWDEFAULT => true,
        else => false,
    };
}

/// 初始窗口 1100×720 DIP，但不超过屏幕工作区的 90%（小屏幕、高缩放时不会出界），并居中。
fn fitToWorkArea(self: *App) void {
    var wa: win32.RECT = undefined;
    if (!win32.SystemParametersInfoW(win32.SPI_GETWORKAREA, 0, &wa, 0).toBool()) return;
    const scale = self.dpi / 96.0;
    const wa_w: f32 = @floatFromInt(wa.right - wa.left);
    const wa_h: f32 = @floatFromInt(wa.bottom - wa.top);
    const w: i32 = @intFromFloat(@min(1100 * scale, wa_w * 0.9));
    const h: i32 = @intFromFloat(@min(720 * scale, wa_h * 0.9));
    const x = wa.left + @divTrunc(wa.right - wa.left - w, 2);
    const y = wa.top + @divTrunc(wa.bottom - wa.top - h, 2);
    _ = win32.SetWindowPos(self.hwnd, null, x, y, w, h, win32.SWP_NOZORDER | win32.SWP_NOACTIVATE);
}

// ======================================================================== 导航

/// push：普通前进（记历史）；no_history：后退/前进/刷新；
/// silent：同一目录静默重扫（目录变化、删除、重命名之后），不清空列表、保留选中和滚动位置。
var watch_tag_counter: usize = 0;

const HistoryMode = enum { push, no_history, silent };

pub fn navigate(self: *App, target_in: []const u16, mode: HistoryMode) !void {
    var sftp_buf: [2048]u16 = undefined;
    // “shell:RecycleBinFolder” 等写法统一成回收站自己的路径
    // `\\server\` 统一成 `\\server`（列出共享，见 netview.zig）
    const target = if (sftpview.isSftpPath(target_in))
        sftpview.normalize(&sftp_buf, target_in)
    else if (binview.isBinPath(target_in))
        binview.path
    else if (recentview.isRecentPath(target_in))
        recentview.path
    else if (recentview.isHomePath(target_in))
        recentview.home_path
    else if (libview.isLibPath(target_in))
        libview.normalize(target_in)
    else if (networkview.isNetworkPath(target_in))
        networkview.path
    else if (devview.isComputer(target_in))
        &[_]u16{}
    else
        netview.normalize(target_in) orelse target_in;
    if (mode != .silent and !self.split.other_in) {
        searchbox.reset(self);
        self.endRename(false);
    }
    if (mode != .silent) {
        self.notice.clearRetainingCapacity();
        self.clearKeep();
    }
    if (mode == .push) {
        try self.back.append(self.gpa, try self.gpa.dupe(u16, self.path.items));
        for (self.forward.items) |p| self.gpa.free(p);
        self.forward.clearRetainingCapacity();
    }
    if (mode != .silent) {
        // 换了文件夹：列标题的筛选清掉（刷新同一个文件夹时保留）
        if (!std.ascii.eqlIgnoreCase(std.mem.sliceAsBytes(self.path.items), std.mem.sliceAsBytes(target))) self.col_filter.clear(self.gpa);
        self.path.clearRetainingCapacity();
        try self.path.appendSlice(self.gpa, target);
        self.updateTitle();
        addressbar.rebuild(self);
        cloudview.syncColumns(self);
    }

    if (!binview.active(self)) binview.clear(self);
    if (!recentview.active(self)) recentview.clear(self);
    if (!galleryview.active(self)) galleryview.clear(self);
    if (!devview.active(self)) devview.clear(self);
    if (sftpview.active(self)) {
        self.loader.invalidate();
        self.stopWatcher();
        zipview.close(self);
        if (mode != .silent) {
            if (viewmem.get(target)) |sv| {
                self.sort_key = sv.sort_key;
                self.sort_dir = sv.sort_dir;
                self.group_by = sv.group;
            } else {
                self.sort_key = .name;
                self.sort_dir = .asc;
                self.group_by = .none;
            }
        }
        try sftpview.load(self, mode == .silent);
        return;
    }
    if (devview.active(self)) {
        self.loader.invalidate();
        self.stopWatcher();
        zipview.close(self);
        if (mode != .silent) {
            if (viewmem.get(target)) |sv| {
                self.sort_key = sv.sort_key;
                self.sort_dir = sv.sort_dir;
                self.group_by = sv.group;
            } else {
                self.sort_key = .name;
                self.sort_dir = .asc;
                self.group_by = .none;
            }
        }
        try devview.load(self, mode == .silent);
        return;
    }
    if (galleryview.active(self)) {
        self.loader.invalidate();
        self.stopWatcher();
        zipview.close(self);
        if (mode != .silent) {
            // 默认：新的在前、按月份分组、大图标（资源管理器的图库就是这样）
            if (viewmem.get(target)) |sv| {
                self.sort_key = sv.sort_key;
                self.sort_dir = sv.sort_dir;
                self.group_by = sv.group;
                self.view = sv.view;
            } else {
                self.sort_key = .modified;
                self.sort_dir = .desc;
                self.group_by = .month;
                self.view = .large;
            }
        }
        try galleryview.load(self);
        return;
    }
    if (recentview.active(self)) {
        self.loader.invalidate();
        self.stopWatcher();
        zipview.close(self);
        if (mode != .silent) {
            // 默认按使用时间从新到旧；用户在这里改过排序就用记下的
            if (viewmem.get(target)) |sv| {
                self.sort_key = sv.sort_key;
                self.sort_dir = sv.sort_dir;
                self.group_by = sv.group;
            } else {
                // 主文件夹默认分成“快速访问 / 最近使用的文件”两组
                self.sort_key = .modified;
                self.sort_dir = .desc;
                self.group_by = if (recentview.home(self)) .section else .none;
            }
        }
        try recentview.load(self);
        return;
    }
    if (libview.active(self)) {
        self.loader.invalidate();
        self.stopWatcher();
        zipview.close(self);
        if (mode != .silent) {
            if (viewmem.get(target)) |sv| {
                self.sort_key = sv.sort_key;
                self.sort_dir = sv.sort_dir;
                self.group_by = sv.group;
            } else {
                self.sort_key = .name;
                self.sort_dir = .asc;
                self.group_by = .none;
            }
        }
        try libview.load(self);
        return;
    }
    if (networkview.active(self)) {
        self.loader.invalidate();
        self.stopWatcher();
        zipview.close(self);
        if (mode != .silent) {
            if (viewmem.get(target)) |sv| {
                self.sort_key = sv.sort_key;
                self.sort_dir = sv.sort_dir;
                self.group_by = sv.group;
            } else {
                // 和资源管理器的“网络”一样按类别分组：计算机、媒体设备、网络基础设施……
                self.sort_key = .name;
                self.sort_dir = .asc;
                self.group_by = .section;
            }
        }
        try networkview.load(self);
        return;
    }
    if (target.len == 0 or binview.active(self)) {
        self.loader.invalidate();
        self.stopWatcher();
        zipview.close(self);
        if (target.len == 0) try self.loadDrives() else try binview.load(self);
        return;
    }
    if (netview.active(self)) {
        self.loader.invalidate();
        self.stopWatcher();
        zipview.close(self);
        try netview.load(self);
        return;
    }
    // 压缩包里面（`…\a.zip\…`）：自己读，不扫目录、不监视
    if (ziparchive.splitPath(self.path.items)) |zlen| {
        self.loader.invalidate();
        self.stopWatcher();
        try zipview.load(self, zlen);
        return;
    }
    zipview.close(self);
    if (mode != .silent) {
        self.status = .loading;
        self.restartWatcher();
        // 这个文件夹记着自己的视图和排序就用上（viewmem.zig）
        if (viewmem.get(target)) |sv| {
            self.sort_key = sv.sort_key;
            self.sort_dir = sv.sort_dir;
            self.group_by = sv.group;
            if (sv.view != self.view) {
                self.view = sv.view;
                grid.onViewChanged(self);
            }
        }
    }
    const sizes = self.wantFolderSizes(target);
    var known: std.ArrayList(loader_mod.Known) = .empty;
    defer known.deinit(self.gpa);
    // 静默刷新（目录变化等）：已经算好的子文件夹大小带过去，不重算；F5 重算
    if (sizes and mode == .silent and self.dirSizesValid()) {
        const sz = self.list.items.items(.size);
        var it = self.dir_known.iterator(.{});
        while (it.next()) |i| known.append(self.gpa, .{ .name = self.list.name(@intCast(i)), .bytes = sz[i] }) catch break;
    }
    _ = try self.loader.start(target, self.sort_key, self.sort_dir, sizes, known.items);
    self.invalidate();
}

/// 这个文件夹要不要算子文件夹大小：设置开着、是本机固定磁盘（网络盘、U 盘、光驱上不在后台遍历）。
fn wantFolderSizes(self: *const App, target: []const u16) bool {
    if (!self.folder_sizes) return false;
    if (target.len < 3 or target[1] != ':' or target[2] != '\\') return false;
    const root: [4:0]u16 = .{ target[0], ':', '\\', 0 };
    return win32.GetDriveTypeW(&root) == 3; // DRIVE_FIXED
}

/// dir_known 对得上当前列表（不是搜索结果、回收站、压缩包、此电脑）。
pub fn dirSizesValid(self: *const App) bool {
    return self.dir_known.bit_length == self.list.len() and self.dir_known.bit_length > 0 and !self.search.active and !self.flatView() and self.zip == null and self.path.items.len > 0;
}

pub fn dirSizeKnown(self: *const App, idx: u32) bool {
    return self.dirSizesValid() and self.dir_known.isSet(idx);
}

/// 后台算好了一批子文件夹大小：填进列表。
fn onDirSize(self: *App, b: *loader_mod.SizeBatch, final: bool) void {
    defer if (final) b.destroy(self.gpa);
    b.posted.store(false, .release);
    if (!self.loader.isCurrent(b.gen) or !self.dirSizesValid() or self.list.len() != b.list_len) return;
    const sz = self.list.items.items(.size);
    var any = false;
    for (b.totals, b.idx, b.names, 0..) |*t, idx, name, i| {
        if (b.applied.isSet(i) or !t.done.load(.acquire)) continue;
        b.applied.set(i);
        if (!std.mem.eql(u16, self.list.name(idx), name)) continue;
        sz[idx] = t.bytes.load(.monotonic);
        self.dir_known.set(idx);
        any = true;
    }
    // 按大小排着的时候，等这一批全部算完再重排一次（边算边排会让行跳来跳去）
    if (final and self.sort_key == .size) return self.resort();
    if (any) self.invalidate();
}

pub fn stopWatcher(self: *App) void {
    if (self.watcher) |w| w.destroy();
    self.watcher = null;
    // 全局递增：双栏时两栏的监视标记不会撞上
    watch_tag_counter +%= 1;
    self.watch_tag = watch_tag_counter;
}

pub fn restartWatcher(self: *App) void {
    self.stopWatcher();
    var buf: [core.path.max_len + 1]u16 = undefined;
    const p = self.path.items;
    if (p.len >= buf.len) return;
    @memcpy(buf[0..p.len], p);
    buf[p.len] = 0;
    self.watcher = watcher_mod.Watcher.start(buf[0..p.len :0], self.hwnd, WM_DIR_CHANGED, self.watch_tag);
}

fn clearKeep(self: *App) void {
    for (self.keep_selected.items) |n| self.gpa.free(n);
    self.keep_selected.clearRetainingCapacity();
    self.keep_scroll = null;
    self.rename_after_load = false;
    self.reveal_after_load = false;
}

/// 删掉选中的项目以后焦点该落在哪一项（按名字）：和资源管理器一样，是第一个被删项后面第一个没被删的；
/// 后面没有了就是前面最近的一个。全删光了返回 null。名字复制进 `out`，列表马上要换掉。
pub fn nextAfterDelete(self: *const App, out: *std.ArrayList(u16)) ?[]const u16 {
    out.clearRetainingCapacity();
    const order = self.list.order.items;
    var first: ?usize = null;
    for (order, 0..) |idx, row| {
        if (idx < self.selected.bit_length and self.selected.isSet(idx)) {
            first = row;
            break;
        }
    }
    const r0 = first orelse return null;
    const isSel = struct {
        fn f(app: *const App, idx: u32) bool {
            return idx < app.selected.bit_length and app.selected.isSet(idx);
        }
    }.f;
    var pick: ?u32 = null;
    for (order[r0..]) |idx| if (!isSel(self, idx)) {
        pick = idx;
        break;
    };
    if (pick == null) {
        var row = r0;
        while (row > 0) {
            row -= 1;
            if (!isSel(self, order[row])) {
                pick = order[row];
                break;
            }
        }
    }
    const idx = pick orelse return null;
    out.appendSlice(self.gpa, self.list.name(idx)) catch return null;
    return out.items;
}

/// 删除之后的刷新：滚动位置不动，选中并聚焦 `next`（nextAfterDelete 算出来的）。
pub fn keepAfterDelete(self: *App, next: ?[]const u16) void {
    self.clearKeep();
    self.select_after_load.clearRetainingCapacity();
    if (next) |n| {
        self.select_after_load.appendSlice(self.gpa, n) catch {};
        if (self.gpa.dupe(u16, n)) |d| {
            self.keep_selected.append(self.gpa, d) catch self.gpa.free(d);
        } else |_| {}
    }
    self.keep_scroll = self.scroll;
    self.reveal_after_load = next != null;
}

/// 搜索结果里删了东西：不重新搜（重搜会清空列表、滚回顶部），只把已经不在磁盘上的那几行拿掉。
/// `names` 是被删的那些行在列表里的名字。
pub fn pruneDeleted(self: *App, names: []const []const u16) void {
    var set: std.HashMapUnmanaged([]const u16, void, NameCtx, 80) = .empty;
    defer set.deinit(self.gpa);
    for (names) |n| set.put(self.gpa, n, {}) catch return searchbox.rerun(self);
    var first_removed: ?usize = null;
    var w: usize = 0;
    var zbuf: [core.path.max_len + 1]u16 = undefined;
    const order = self.list.order.items;
    for (order, 0..) |idx, row| {
        const gone = set.contains(self.list.name(idx)) and if (self.fullPathZ(&zbuf, idx)) |z| win32.GetFileAttributesW(z) == win32.INVALID_FILE_ATTRIBUTES else false;
        if (gone) {
            if (first_removed == null) first_removed = row;
            self.list.uncount(idx);
            if (idx < self.selected.bit_length) self.selected.unset(idx);
            continue;
        }
        order[w] = idx;
        w += 1;
    }
    self.list.order.shrinkRetainingCapacity(w);
    if (first_removed) |r0| {
        self.selected.unsetAll();
        if (w > 0) {
            const row: u32 = @intCast(@min(r0, w - 1));
            self.focus = row;
            self.anchor = row;
            self.selected.set(order[row]);
        } else {
            self.focus = null;
            self.anchor = null;
        }
        self.clampScroll();
        self.ensureVisible();
    }
    self.invalidate();
}

/// 静默重扫当前目录：记下选中项（按名字）、焦点和滚动位置，扫完后恢复。
pub fn refreshSilent(self: *App) void {
    if (self.path.items.len == 0) return;
    if (self.search.active) return searchbox.rerun(self);
    self.clearKeep();
    var it = self.selected.iterator(.{});
    while (it.next()) |idx| {
        const n = self.gpa.dupe(u16, self.list.name(@intCast(idx))) catch break;
        self.keep_selected.append(self.gpa, n) catch {
            self.gpa.free(n);
            break;
        };
    }
    self.select_after_load.clearRetainingCapacity();
    if (self.focus) |row| self.select_after_load.appendSlice(self.gpa, self.list.name(self.rowIdx(row))) catch {};
    self.keep_scroll = self.scroll;
    self.reloadSilent();
}

/// 用已经设好的 keep_* / select_after_load 重扫。
pub fn reloadSilent(self: *App) void {
    var buf: [core.path.max_len]u16 = undefined;
    const p = buf[0..self.path.items.len];
    @memcpy(p, self.path.items);
    self.navigate(p, .silent) catch |e| self.report(e);
}

/// 扫描完成后只选中并聚焦 `name`（新建、重命名之后）。
pub fn keepOnly(self: *App, name: []const u16, rename: bool) void {
    self.clearKeep();
    self.select_after_load.clearRetainingCapacity();
    self.select_after_load.appendSlice(self.gpa, name) catch {};
    if (self.gpa.dupe(u16, name)) |n| {
        self.keep_selected.append(self.gpa, n) catch self.gpa.free(n);
    } else |_| {}
    self.keep_scroll = self.scroll;
    self.rename_after_load = rename;
}

/// 新建 / 粘贴 / 放进来的东西写到哪个文件夹：普通文件夹就是它自己；在某个库里是库的默认保存位置
/// （资源管理器的做法：库里“新建”“粘贴”都进默认保存位置）；回收站、最近使用的文件、网络、压缩包里没有。
pub fn writeDir(self: *const App) ?[]const u16 {
    if (libview.inLibrary(self)) {
        const lib = libview.current(self) orelse return null;
        return if (lib.folders.len > 0) lib.folders[0] else null;
    }
    if (self.path.items.len == 0 or self.flatView() or netview.active(self) or zipview.active(self) or devview.active(self) or sftpview.active(self)) return null;
    return self.path.items;
}

/// 刚在 `dir` 里新建了 `name`：刷新后选中它（`rename` 时进入重命名）。列表里是完整路径的视图（库）按完整路径找。
pub fn keepNew(self: *App, dir: []const u16, name: []const u16, rename: bool) void {
    if (!self.fullNames()) return self.keepOnly(name, rename);
    var buf: [core.path.max_len]u16 = undefined;
    const full = core.path.join(&buf, dir, name) catch return;
    self.keepOnly(full, rename);
}

fn goUp(self: *App) !void {
    if (self.path.items.len == 0) return;
    // SFTP：按 / 一级级往上，到服务器根为止
    if (sftpview.active(self)) {
        const cur = self.path.items;
        const up = sftpview.parent(cur) orelse return;
        self.select_after_load.clearRetainingCapacity();
        try self.select_after_load.appendSlice(self.gpa, sftpview.title(cur));
        var ub: [2048]u16 = undefined;
        if (up.len > ub.len) return;
        @memcpy(ub[0..up.len], up);
        return self.navigate(ub[0..up.len], .push);
    }
    // 设备里：一层层往上，设备根的上一级是此电脑（选中刚才所在的那一项）
    if (devview.active(self)) {
        const cur = self.path.items;
        const cut = std.mem.lastIndexOfScalar(u16, cur, '\\').?;
        self.select_after_load.clearRetainingCapacity();
        try self.select_after_load.appendSlice(self.gpa, cur[cut + 1 ..]);
        var ub: [core.path.max_len]u16 = undefined;
        const up = devview.parent(cur);
        @memcpy(ub[0..up.len], up);
        return self.navigate(ub[0..up.len], .push);
    }
    // 库：“库\文档”的上一级是“库”（选中“文档”），“库”的上一级是此电脑
    if (networkview.active(self)) return self.navigate(&.{}, .push);
    if (libview.active(self)) {
        self.select_after_load.clearRetainingCapacity();
        if (!libview.inLibrary(self)) return self.navigate(&.{}, .push);
        try self.select_after_load.appendSlice(self.gpa, self.path.items[libview.root.len + 1 ..]);
        return self.navigate(libview.root, .push);
    }
    // 记下当前文件夹名，加载完上一级后选中它
    const cur = self.path.items;
    const name_start = if (std.mem.lastIndexOfScalar(u16, cur, '\\')) |i| i + 1 else 0;
    self.select_after_load.clearRetainingCapacity();
    try self.select_after_load.appendSlice(self.gpa, if (core.path.parent(cur) == null) cur[0..2] else cur[name_start..]);

    var buf: [core.path.max_len]u16 = undefined;
    // `\\srv\share` 的上一级是 `\\srv`（列出共享），选中刚才的共享
    const up: []const u16 = core.path.parent(cur) orelse if (core.path.kind(cur) == .unc_root) blk: {
        const trimmed = std.mem.trimEnd(u16, cur, &.{ '\\', '/' });
        const sep = 2 + (std.mem.indexOfAny(u16, trimmed[2..], &.{ '\\', '/' }) orelse unreachable);
        self.select_after_load.clearRetainingCapacity();
        try self.select_after_load.appendSlice(self.gpa, trimmed[sep + 1 ..]);
        break :blk trimmed[0..sep];
    } else &[_]u16{};
    @memcpy(buf[0..up.len], up);
    try self.navigate(buf[0..up.len], .push);
}

fn goBack(self: *App) !void {
    const p = self.back.pop() orelse return;
    defer self.gpa.free(p);
    try self.forward.append(self.gpa, try self.gpa.dupe(u16, self.path.items));
    try self.navigate(p, .no_history);
}

fn goForward(self: *App) !void {
    const p = self.forward.pop() orelse return;
    defer self.gpa.free(p);
    try self.back.append(self.gpa, try self.gpa.dupe(u16, self.path.items));
    try self.navigate(p, .no_history);
}

pub fn refresh(self: *App) !void {
    self.nav.refreshLinux(self.gpa);
    navpane.clampScroll(self);
    // 主文件夹：快速访问 / 收藏可能在资源管理器里改过，重新读一遍（读完会再列一次主文件夹）
    if (recentview.home(self)) quickpins.refresh(self, true);
    var name_buf: [256]u16 = undefined;
    var name: []const u16 = &.{};
    if (self.focus) |row| {
        const n = self.list.name(self.rowIdx(row));
        if (n.len <= name_buf.len) {
            @memcpy(name_buf[0..n.len], n);
            name = name_buf[0..n.len];
        }
    }
    var buf: [core.path.max_len]u16 = undefined;
    const p = buf[0..self.path.items.len];
    @memcpy(p, self.path.items);
    try self.navigate(p, .no_history);
    self.select_after_load.clearRetainingCapacity();
    try self.select_after_load.appendSlice(self.gpa, name);
}

pub fn buttonEnabled(self: *const App, b: Button) bool {
    return switch (b) {
        .back => self.back.items.len > 0,
        .forward => self.forward.items.len > 0,
        .up, .refresh => self.path.items.len > 0,
    };
}

pub fn pressButton(self: *App, b: Button) !void {
    if (!self.buttonEnabled(b)) return;
    switch (b) {
        .back => try self.goBack(),
        .forward => try self.goForward(),
        .up => try self.goUp(),
        .refresh => try self.refresh(),
    }
}

/// 打开焦点项：文件夹进入，文件交给系统文件关联（ShellExecuteW）。
fn openSelected(self: *App) !void {
    if (libview.openFocused(self) or networkview.openFocused(self)) return;
    const row = self.focus orelse return;
    const idx = self.list.order.items[row];
    const name = self.list.name(idx);
    const attrs = self.list.items.items(.attrs)[idx];

    // 回收站：和资源管理器一样，打开 = 看属性（原位置、删除日期）
    if (binview.active(self)) return self.invokeOnSelection("properties");
    if (devview.active(self)) return devview.open(self, idx);
    if (sftpview.active(self)) return sftpview.open(self, idx);
    var buf: [core.path.max_len + 1]u16 = undefined;
    if (drivesview.active(self) and devview.isDeviceRow(name)) {
        const full = try core.path.join(buf[0..core.path.max_len], devview.computer, name);
        return self.navigate(full, .push);
    }
    if (drivesview.active(self)) {
        // 驱动器视图：名字是 "C:"，进入 "C:\\"
        buf[0] = name[0];
        buf[1] = ':';
        buf[2] = '\\';
        return self.openFolder(buf[0..3]);
    }
    if (zipview.active(self) and !attrs.DIRECTORY) return zipview.openEntry(self, idx);
    // 最近使用的文件：名字就是完整路径
    const full = if (self.fullNames()) blk: {
        if (name.len >= buf.len) return;
        @memcpy(buf[0..name.len], name);
        break :blk buf[0..name.len];
    } else try core.path.join(buf[0..core.path.max_len], self.path.items, name);
    // 文件夹，以及 .zip（和资源管理器一样当文件夹打开）
    if (attrs.DIRECTORY and !zipview.active(self)) {
        try self.openFolder(full);
    } else if (attrs.DIRECTORY or (core.filetype.isArchive(name) and !self.search.active)) {
        try self.navigate(full, .push);
    } else {
        buf[full.len] = 0;
        const z: [*:0]const u16 = buf[0..full.len :0];
        // 返回值 > 32 表示成功（shellapi.h 文档约定）
        _ = win32.ShellExecuteW(self.hwnd, null, z, null, null, win32.SW_SHOWNORMAL);
    }
}

/// 打开一个文件夹：平常在当前窗口进去；文件夹选项选了“在不同窗口中打开不同的文件夹”时开一个新窗口。
fn openFolder(self: *App, full: []const u16) !void {
    if (self.view_opts.new_window and !isVirtualPath(full)) return self.newWindowAt(full);
    try self.navigate(full, .push);
}

pub fn openFocused(self: *App) void {
    self.openSelected() catch |e| self.report(e);
}

pub fn nsSince(t0: i64) u64 {
    var freq: i64 = 1;
    _ = std.os.windows.ntdll.RtlQueryPerformanceFrequency(&freq);
    return @intCast(@divTrunc(@as(i128, qpc() - t0) * std.time.ns_per_s, freq));
}

/// 中键点文件夹：在新标签页打开（资源管理器的行为）。文件不处理。
fn openRowInNewTab(self: *App, row: u32) void {
    if (self.flatView()) return;
    const idx = self.rowIdx(row);
    if (!self.list.items.items(.attrs)[idx].DIRECTORY) return;
    const buf = self.gpa.alloc(u16, core.path.max_len) catch return;
    defer self.gpa.free(buf);
    const name = self.list.name(idx);
    const full = if (drivesview.active(self) and devview.isDeviceRow(name))
        core.path.join(buf, devview.computer, name) catch return
    else if (drivesview.active(self)) blk: {
        buf[0] = name[0];
        buf[1] = ':';
        buf[2] = '\\';
        break :blk buf[0..3];
    } else core.path.join(buf, self.path.items, name) catch return;
    tabs_mod.open(self, full);
}

pub fn loadDrives(self: *App) !void {
    self.list.deinit(self.gpa);
    self.list = .{};
    const mask = win32.GetLogicalDrives();
    var letter: u5 = 0;
    while (true) : (letter += 1) {
        if (mask & (@as(u32, 1) << letter) != 0) {
            const name = [_]u16{ 'A' + @as(u16, letter), ':' };
            try self.list.append(self.gpa, &name, .{ .attrs = .{ .DIRECTORY = true }, .size = 0, .mtime = 0 });
        }
        if (letter == 25) break;
    }
    // 手机、相机这类便携设备也列在这里（资源管理器的“设备和驱动器”）
    try devview.appendDevices(self);
    drivesview.refresh(self);
    try self.sortList();
    self.status = .idle;
    try self.resetSelection();
    self.applyAfterLoad();
    self.invalidate();
}

fn onScanDone(self: *App, r: *loader_mod.Result) void {
    if (!self.loader.isCurrent(r.gen)) {
        r.destroy(self.gpa);
        return;
    }
    defer r.destroy(self.gpa);
    if (r.err) |e| {
        if (e == error.Canceled) return;
        self.status = .{ .failed = e };
        self.list.deinit(self.gpa);
        self.list = .{};
    } else {
        // 把扫描结果“偷”过来，避免拷贝；r.list 置空后再 destroy。
        self.list.deinit(self.gpa);
        self.list = r.list;
        r.list = .{};
        self.dir_known.deinit(self.gpa);
        self.dir_known = r.dir_known;
        r.dir_known = .{};
        self.status = .{ .ok = .{ .elapsed_ns = r.elapsed_ns, .sort_ns = r.sort_ns } };
        // 扫描期间用户可能改了排序方式
        // 按属性列排的话扫描线程没有值，这里再排（顺带把没读过的排队去读）
        if (r.sort_key != self.sort_key or r.sort_dir != self.sort_dir or entries.isExt(self.sort_key)) {
            if (entries.isExt(self.sort_key)) propcols.onNavigate(self);
            self.sortList() catch {};
        } else {
            colfilter.apply(self);
            groupview.compute(self);
        }
    }
    self.resetSelection() catch {};
    infotip.hide(self);
    if (self.view_opts.nav_expand) self.revealInNav();
    propcols.onNavigate(self);
    self.applyAfterLoad();
    self.invalidate();
}

pub fn resetSelection(self: *App) !void {
    self.selected.resize(self.gpa, self.list.len(), false) catch |e| {
        self.selected.deinit(self.gpa);
        self.selected = .{};
        return e;
    };
    self.selected.unsetAll();
    self.focus = if (self.list.rows() > 0) 0 else null;
    self.anchor = self.focus;
}

fn findRow(self: *const App, want: []const u16) ?u32 {
    if (want.len == 0) return null;
    for (self.list.order.items, 0..) |idx, row| {
        const name = self.list.name(idx);
        if (name.len == want.len and startsWithIgnoreCase(name, want)) return @intCast(row);
    }
    return null;
}

/// 新列表到手后：恢复选中项 / 焦点 / 滚动位置，或者按“返回上一级时选中刚离开的文件夹”处理。
pub fn applyAfterLoad(self: *App) void {
    defer {
        self.select_after_load.clearRetainingCapacity();
        const rename = self.rename_after_load and !self.split.other_in;
        self.clearKeep();
        if (rename) self.beginRename();
    }
    if (self.keep_scroll) |sc| {
        // 静默刷新：按名字找回选中项。用哈希集合，选中几万个也只是一遍扫描。
        if (self.keep_selected.items.len > 0) {
            var set: std.HashMapUnmanaged([]const u16, void, NameCtx, 80) = .empty;
            defer set.deinit(self.gpa);
            for (self.keep_selected.items) |n| set.put(self.gpa, n, {}) catch break;
            for (self.list.order.items) |i| {
                if (set.contains(self.list.name(i))) self.selected.set(i);
            }
        }
        if (self.findRow(self.select_after_load.items)) |row| {
            self.focus = row;
            self.anchor = row;
        }
        self.jumpTo(sc);
        if (self.rename_after_load or self.reveal_after_load) self.ensureVisible();
        return;
    }
    self.jumpTo(0);
    if (self.findRow(self.select_after_load.items)) |row| self.selectOnly(row);
    self.ensureVisible();
}

const NameCtx = struct {
    pub fn hash(_: NameCtx, k: []const u16) u64 {
        return std.hash.Wyhash.hash(0, std.mem.sliceAsBytes(k));
    }
    pub fn eql(_: NameCtx, a: []const u16, b: []const u16) bool {
        return std.mem.eql(u16, a, b);
    }
};

pub fn setSort(self: *App, key: entries.SortKey) void {
    if (self.sort_key == key) {
        self.sort_dir = if (self.sort_dir == .asc) .desc else .asc;
    } else {
        self.sort_key = key;
        self.sort_dir = .asc;
    }
    self.rememberView();
    self.resort();
}

/// 分组依据（资源管理器右键“分组依据”）。
pub fn setGroup(self: *App, k: core.groups.Key) void {
    self.group_by = k;
    self.rememberView();
    self.resort();
}

/// 记下这个文件夹的视图和排序（用户改了才调）。
pub fn rememberView(self: *const App) void {
    if (self.path.items.len == 0 or binview.active(self) or self.zip != null) return;
    viewmem.put(self.path.items, .{ .view = self.view, .sort_key = self.sort_key, .sort_dir = self.sort_dir, .group = self.group_by });
}

/// 按当前排序方式排序，再按分组依据分组。
pub fn sortList(self: *App) Allocator.Error!void {
    self.props.sort_wait = false; // sortVals / groupVals 里有没读到的会再记上
    if (entries.isExt(self.sort_key)) {
        const v = propcols.sortVals(self);
        defer v.free(self.gpa);
        try self.list.sortWith(self.gpa, self.sort_key, self.sort_dir, v.ext);
    } else try self.list.sort(self.gpa, self.sort_key, self.sort_dir);
    drivesview.filterEmpty(self);
    colfilter.apply(self);
    groupview.compute(self);
}

/// 按当前排序方式重排（焦点和范围起点跟着条目走）。
pub fn resort(self: *App) void {
    // 选择按条目下标记录，不受排序影响；焦点和范围起点是“显示行”，要换算回去
    const focus_idx: ?u32 = if (self.focus) |row| self.rowIdx(row) else null;
    const anchor_idx: ?u32 = if (self.anchor) |row| self.rowIdx(row) else null;
    self.sortList() catch return;
    if (focus_idx) |want| self.focus = @intCast(std.mem.indexOfScalar(u32, self.list.order.items, want).?);
    if (anchor_idx) |want| self.anchor = @intCast(std.mem.indexOfScalar(u32, self.list.order.items, want).?);
    self.ensureVisible();
    self.invalidate();
}

pub fn updateTitle(self: *App) void {
    var buf: [core.path.max_len + 16]u16 = undefined;
    const prefix = L("zfe — ");
    @memcpy(buf[0..prefix.len], prefix);
    // “在标题栏中显示完整路径”关着时和资源管理器一样只显示文件夹名
    var db: [core.path.max_len]u16 = undefined;
    const p: []const u16 = if (self.path.items.len == 0) i18n.T("此电脑") else if (self.view_opts.full_path) addressbar.displayPath(&db, self.path.items) else history.label(self.path.items);
    const n = @min(p.len, buf.len - prefix.len - 1);
    @memcpy(buf[prefix.len..][0..n], p[0..n]);
    buf[prefix.len + n] = 0;
    _ = win32.SetWindowTextW(self.hwnd, buf[0 .. prefix.len + n :0]);
}

fn wantPalette(self: *const App) theme.Palette {
    const base: *const theme.Palette = switch (self.theme_mode) {
        .system => theme.current(),
        .light => &theme.light,
        .dark => &theme.dark,
        .black => &theme.black,
        .warm => &theme.warm,
    };
    if (!self.system_accent) return base.*;
    const accent = theme.systemAccent(base.dark) orelse return base.*;
    return theme.withAccent(base.*, accent);
}

/// 建窗口之前定下配色（主题设置在 create 里先读好）。
fn initPalette(self: *App) void {
    self.pal_buf = self.wantPalette();
    self.pal = &self.pal_buf;
}

fn onThemeMaybeChanged(self: *App) void {
    const p = self.wantPalette();
    const mica = theme.micaWanted();
    if (std.meta.eql(p, self.pal_buf) and mica == self.mica) return;
    self.pal_buf = p;
    self.pal = &self.pal_buf;
    self.applyFrame(mica);
}

/// 重新设置标题栏 / Mica / 扩展框架。开关 Mica 时渲染目标的 alpha 模式跟着变，要重建。
fn applyFrame(self: *App, mica: bool) void {
    self.mica = mica;
    theme.applyToWindow(self.hwnd, self.pal, mica, self.frameTopPx());
    self.updateCaptionWidth();
    self.invalidate();
}

/// 不用 Mica 时框架往客户区顶部扩展多少像素：整条标签栏。
fn frameTopPx(self: *const App) i32 {
    return @intFromFloat(@round(tabs_h * self.dpi / 96));
}

/// 上边缘拖动调整大小的那一条（像素）：和系统边框一样粗。
fn resizeBorderPx(self: *const App) i32 {
    const d: u32 = @intFromFloat(self.dpi);
    return win32.GetSystemMetricsForDpi(win32.SM_CYFRAME, d) + win32.GetSystemMetricsForDpi(win32.SM_CXPADDEDBORDER, d);
}

/// 问 DWM 标题栏按钮有多宽；取不到（旧系统）就按 Windows 11 的 3 × 46 DIP。
fn updateCaptionWidth(self: *App) void {
    var r: win32.RECT = undefined;
    if (win32.DwmGetWindowAttribute(self.hwnd, win32.DWMWA_CAPTION_BUTTON_BOUNDS, &r, @sizeOf(win32.RECT)) >= 0 and r.right > r.left) {
        self.caption_w = self.toDip(r.right - r.left);
    } else self.caption_w = 138;
}

/// 标签页放进标题栏：去掉系统标题栏和上边框，左右下边框照旧（Windows Terminal 也是这么做的）。
/// 最大化时窗口会超出屏幕一圈边框，上面要让出这么多，不然标签页被切掉。
fn onNcCalcSize(self: *App, hwnd: win32.HWND, wp: win32.WPARAM, lp: win32.LPARAM) win32.LRESULT {
    const params: *win32.NCCALCSIZE_PARAMS = @ptrFromInt(@as(usize, @bitCast(lp)));
    const top = params.rgrc[0].top;
    const r = win32.DefWindowProcW(hwnd, win32.WM_NCCALCSIZE, wp, lp);
    if (r != 0) return r;
    params.rgrc[0].top = top;
    if (win32.IsZoomed(hwnd).toBool()) params.rgrc[0].top += self.resizeBorderPx();
    return 0;
}

/// 系统给的边框（左右下）照用；客户区最上面一条是“上边框”；标签栏里没有标签页的地方当标题栏（拖动、双击最大化、右键系统菜单）。
fn onNcHitTest(self: *App, hwnd: win32.HWND, wp: win32.WPARAM, lp: win32.LPARAM) win32.LRESULT {
    // 到这里说明 DwmDefWindowProc 没认领：最大化时它有时认不出自己画的标题栏按钮（用户报的：最大化后
    // 最小化 / 还原 / 关闭都点不了），按 DWM 报的按钮位置自己判断，点击在 onNcButton 里处理
    if (captionButtonAt(hwnd, win32.xParam(lp), win32.yParam(lp))) |ht| return ht;
    const r = win32.DefWindowProcW(hwnd, win32.WM_NCHITTEST, wp, lp);
    if (r != win32.HTCLIENT) return r;
    var pt: win32.POINT = .{ .x = win32.xParam(lp), .y = win32.yParam(lp) };
    _ = win32.ScreenToClient(hwnd, &pt);
    if (!win32.IsZoomed(hwnd).toBool() and pt.y >= 0 and pt.y < self.resizeBorderPx()) return win32.HTTOP;
    const x = self.toDip(pt.x);
    const y = self.toDip(pt.y);
    if (y < tabs_h and self.hitTest(x, y) == .none) return win32.HTCAPTION;
    return win32.HTCLIENT;
}

/// 屏幕坐标 (sx, sy) 落在哪个标题栏按钮上（DWMWA_CAPTION_BUTTON_BOUNDS 是相对窗口左上角的矩形，
/// 三个按钮等宽：最小化、最大化 / 还原、关闭）。
fn captionButtonAt(hwnd: win32.HWND, sx: i32, sy: i32) ?win32.LRESULT {
    var b: win32.RECT = undefined;
    if (win32.DwmGetWindowAttribute(hwnd, win32.DWMWA_CAPTION_BUTTON_BOUNDS, &b, @sizeOf(win32.RECT)) < 0 or b.right <= b.left) return null;
    var wr: win32.RECT = undefined;
    if (!win32.GetWindowRect(hwnd, &wr).toBool()) return null;
    const x = sx - wr.left;
    const y = sy - wr.top;
    if (x < b.left or x >= b.right or y < b.top or y >= b.bottom) return null;
    const w = @divTrunc(b.right - b.left, 3);
    if (w <= 0) return null;
    return switch (@min(2, @divTrunc(x - b.left, w))) {
        0 => win32.HTMINBUTTON,
        1 => win32.HTMAXBUTTON,
        else => win32.HTCLOSE,
    };
}

/// DWM 没接手的标题栏按钮点击：按下记住是哪个，在同一个按钮上松开才执行（和系统按钮一样）。
fn onNcButton(self: *App, hwnd: win32.HWND, msg: u32, wp: win32.WPARAM) bool {
    const ht: win32.LRESULT = @bitCast(wp);
    if (ht != win32.HTMINBUTTON and ht != win32.HTMAXBUTTON and ht != win32.HTCLOSE) {
        self.nc_pressed = 0;
        return false;
    }
    if (msg == win32.WM_NCLBUTTONDOWN) {
        self.nc_pressed = ht;
        return true;
    }
    const pressed = self.nc_pressed;
    self.nc_pressed = 0;
    if (pressed != ht) return true;
    const sc: usize = switch (ht) {
        win32.HTMINBUTTON => win32.SC_MINIMIZE,
        win32.HTMAXBUTTON => if (win32.IsZoomed(hwnd).toBool()) win32.SC_RESTORE else win32.SC_MAXIMIZE,
        else => win32.SC_CLOSE,
    };
    _ = win32.PostMessageW(hwnd, win32.WM_SYSCOMMAND, sc, 0);
    return true;
}

// ======================================================================== 几何

fn rowCount(self: *const App) u32 {
    return @intCast(self.list.order.items.len);
}

pub fn listTop(self: *const App) f32 {
    // 图标视图没有列标题（和资源管理器一样）
    return if (self.view == .details) chrome_h + header_h else chrome_h;
}

/// 一“行”有多高：详细信息视图是一行，图标视图是一排格子；列表视图横向滚动，是一列有多宽。
fn lineH(self: *const App) f32 {
    if (grid.horizontal(self)) return grid.cellOf(self).w;
    return if (self.view == .details) row_h else grid.cellOf(self).h;
}

/// 沿滚动方向能看到多长：一般是列表的高度，列表视图是宽度。
fn viewExtent(self: *const App) f32 {
    return if (grid.horizontal(self)) grid.viewWidth(self) else self.listHeight();
}

/// 列表内容的总高度（不分组时 = 排数 × 每排高）。
fn contentHeight(self: *const App) f32 {
    if (groupview.active(self)) return groupview.contentHeight(self);
    return @as(f32, @floatFromInt(self.lineCount())) * self.lineH();
}

/// 第 `row` 行所在那一排的顶边（内容坐标：0 = 列表顶，不含滚动）。
pub fn rowTop(self: *const App, row: u32) f32 {
    if (groupview.active(self)) return groupview.rowPos(self, row).y;
    return @as(f32, @floatFromInt(self.lineOf(row))) * self.lineH();
}

fn lineCount(self: *const App) u32 {
    if (self.view == .details) return self.rowCount();
    if (grid.horizontal(self)) {
        const k = grid.perCol(self);
        return (self.rowCount() + k - 1) / k;
    }
    const n = grid.cols(self);
    return (self.rowCount() + n - 1) / n;
}

fn lineOf(self: *const App, row: u32) u32 {
    if (grid.horizontal(self)) return row / grid.perCol(self);
    return if (self.view == .details) row else row / grid.cols(self);
}

/// 第 `row` 行在窗口里的位置（DIP，已减去滚动；可能在列表区域外面）。
pub fn rowRect(self: *const App, row: u32) d2d.RectF {
    if (grid.isGrid(self)) return grid.cellRect(self, row);
    const t = self.listTop() + self.rowTop(row) - self.scroll;
    return .{ .left = self.listLeft(), .top = t, .right = self.contentRight(), .bottom = t + row_h };
}

pub fn listHeight(self: *const App) f32 {
    return @max(0, self.height - self.listTop() - self.statusH());
}

pub fn contentRight(self: *const App) f32 {
    return self.paneRight() - scroll_area_w;
}

/// 文件列表区域的左边（导航窗格的右边；双栏时是这一栏的左边）。
pub fn listLeft(self: *const App) f32 {
    return split_mod.bounds(self).l;
}

/// 文件区（一栏或两栏）的右边：预览窗格打开时是它的左边。
pub fn filesRight(self: *const App) f32 {
    return self.width - preview_mod.paneWidth(self);
}

fn paneRight(self: *const App) f32 {
    return split_mod.bounds(self).r;
}

/// 名称列最窄留多少（图标右边）。
const name_min_w: f32 = 80;

/// 详细信息视图里名称文字左边留的宽度：边距 + （复选框）+ 图标。
fn lead(self: *const App) f32 {
    return pad + icon_slot + self.checkSlot();
}

fn checkSlot(self: *const App) f32 {
    return if (self.view_opts.check_boxes) check_slot else 0;
}

/// 详细信息视图第 `y` 行的复选框（行和名称标题共用这个横向位置）。
fn detailCheckRect(self: *const App, y: f32, h: f32) d2d.RectF {
    const x = self.listLeft() + pad - 2;
    const cy = y + h / 2;
    return .{ .left = x, .top = cy - check_size / 2, .right = x + check_size, .bottom = cy + check_size / 2 };
}

/// 点在复选框上（比框本身宽一圈，好点中）？详细信息视图按 x 判断，图标类视图看格子左上角。
fn onCheckBox(self: *const App, row: u32, x: f32, y: f32) bool {
    if (!self.view_opts.check_boxes) return false;
    if (self.view == .details) return x >= self.listLeft() and x < self.listLeft() + pad + check_slot - 4;
    const r = grid.checkRect(self, grid.cellRect(self, row));
    return x >= r.left - 4 and x < r.right + 4 and y >= r.top - 4 and y < r.bottom + 4;
}

/// 单击打开模式下悬停的名字加下划线（资源管理器“通过单击打开项目（指向时加下划线）”）。
pub fn underlineName(self: *App, p: Painter, s: []const u16, f: *dwrite.TextFormat, left: f32, right: f32, y: f32, color: d2d.ColorF, center: bool) void {
    const w = @min(self.gfx.dw.measure(s, f), right - left);
    if (w <= 0) return;
    const x0 = if (center) (left + right - w) / 2 else left;
    p.hline(x0, x0 + w, y, color);
}

/// 复选框：没勾是空心圆角框，勾上是强调色底加白勾（Win11 的样式）。
pub fn drawCheck(p: Painter, pal: *const theme.Palette, r: d2d.RectF, on: bool) void {
    if (on) {
        p.fillRound(r, 3, pal.accent);
        p.brush.setColor(pal.content);
        const w = r.right - r.left;
        const a: d2d.Point2F = .{ .x = r.left + w * 0.24, .y = r.top + w * 0.52 };
        const m: d2d.Point2F = .{ .x = r.left + w * 0.42, .y = r.top + w * 0.70 };
        const z: d2d.Point2F = .{ .x = r.left + w * 0.78, .y = r.top + w * 0.32 };
        p.rt.drawLine(a, m, p.b(), 1.6);
        p.rt.drawLine(m, z, p.b(), 1.6);
    } else {
        p.fillRound(r, 3, pal.field);
        p.strokeRound(insetRect(r, 0.5), 3, pal.text2, 1);
    }
}

/// 名字的颜色：打开“彩色显示”时加密绿、压缩蓝；隐藏的项目淡一些。
pub fn nameColor(self: *const App, a: entries.Attributes) d2d.ColorF {
    if (self.view_opts.comp_color) {
        if (a.ENCRYPTED) return self.pal.encrypted;
        if (a.COMPRESSED) return self.pal.compressed;
    }
    return if (a.HIDDEN) self.pal.text3 else self.pal.text;
}

fn nameRight(self: *const App) f32 {
    return @max(self.listLeft() + self.lead() + name_min_w, self.contentRight() - self.columns.total());
}

/// 第 `i` 列（不含名称）的左右边。列太多放不下时往右伸出去（被裁掉），名称不再变窄。
fn colRect(self: *const App, i: usize) struct { left: f32, right: f32 } {
    const l = self.columns.left(self.nameRight(), i);
    return .{ .left = l, .right = l + self.columns.cols[i].width };
}

pub fn addressRect(self: *const App) d2d.RectF {
    const left = Button.refresh.rect().right + 8;
    return .{ .left = left, .top = btn_y, .right = @max(left + 40, self.searchRect().left - 8), .bottom = btn_y + btn_size };
}

/// 工具栏最右边的搜索框。
pub fn searchRect(self: *const App) d2d.RectF {
    const w = std.math.clamp(self.width * 0.22, 150, 300);
    const right = self.width - pad;
    return .{ .left = right - w, .top = btn_y, .right = right, .bottom = btn_y + btn_size };
}

fn maxScroll(self: *const App) f32 {
    return @max(0, self.contentHeight() - self.viewExtent());
}

pub fn clampScroll(self: *App) void {
    const m = self.maxScroll();
    self.scroll = std.math.clamp(self.scroll, 0, m);
    self.scroll_target = std.math.clamp(self.scroll_target, 0, m);
}

/// 立即跳到某个位置（键盘导航、拖动滚动条都不做动画，和系统一致）。
pub fn jumpTo(self: *App, y: f32) void {
    self.scroll = y;
    self.scroll_target = y;
    self.clampScroll();
}

pub fn ensureVisible(self: *App) void {
    const row = self.focus orelse return self.clampScroll();
    const lh = self.lineH();
    var y = self.rowTop(row);
    var t = self.scroll_target;
    // 分组时每组第一排连同组标题一起露出来
    if (groupview.active(self) and groupview.inFirstLine(self, row)) y -= groupview.header_h;
    if (y < t) t = y;
    const ext = self.viewExtent();
    if (y + lh > t + ext) t = y + lh - ext;
    self.jumpTo(t);
}

/// 滚动条滑块的位置；内容不超过一屏时返回 null。
fn thumbRect(self: *const App, wide: bool) ?d2d.RectF {
    if (grid.horizontal(self)) {
        // 列表视图：横向滚动条在列表下边
        const view_w = self.viewExtent();
        const content_w = self.contentHeight();
        if (content_w <= view_w or view_w <= 0) return null;
        const inset: f32 = 3;
        const l0 = self.listLeft() + inset;
        const track_w = self.contentRight() - inset - l0;
        const thumb_w = @max(32, track_w * view_w / content_w);
        const ms = self.maxScroll();
        const frac = if (ms > 0) self.scroll / ms else 0;
        const lx = l0 + (track_w - thumb_w) * frac;
        const h: f32 = if (wide) 7 else 3;
        const bottom = self.listTop() + self.listHeight() - inset;
        return .{ .left = lx, .top = bottom - h, .right = lx + thumb_w, .bottom = bottom };
    }
    const view_h = self.listHeight();
    const content_h = self.contentHeight();
    if (content_h <= view_h or view_h <= 0) return null;
    const inset: f32 = 3;
    const track_h = view_h - 2 * inset;
    const thumb_h = @max(32, track_h * view_h / content_h);
    const ms = self.maxScroll();
    const frac = if (ms > 0) self.scroll / ms else 0;
    const top = self.listTop() + inset + (track_h - thumb_h) * frac;
    const w: f32 = if (wide) 7 else 3;
    const right = self.paneRight() - inset;
    return .{ .left = right - w, .top = top, .right = right, .bottom = top + thumb_h };
}

pub fn hitTest(self: *const App, x: f32, y: f32) Hit {
    if (x < 0 or y < 0 or x >= self.width or y >= self.height) return .none;
    if (y < tabs_h) return tabs_mod.hitTest(self, x, y);
    if (y >= cmdbar.top() and y < chrome_h) {
        if (cmdbar.hitTest(self, x, y)) |c| return .{ .cmd = c };
        const sb = split_mod.buttonRect(self);
        if (x >= sb.left and x < sb.right and y >= sb.top and y < sb.bottom) return .split_toggle;
        const pb = preview_mod.buttonRect(self);
        if (x >= pb.left and x < pb.right and y >= pb.top and y < pb.bottom) return .preview_toggle;
        return .none;
    }
    if (y < chrome_h) {
        inline for (comptime std.enums.values(Button)) |b| {
            const r = b.rect();
            if (x >= r.left and x < r.right and y >= r.top and y < r.bottom) return .{ .button = b };
        }
        const a = self.addressRect();
        if (x >= a.left and x < a.right and y >= a.top and y < a.bottom) return addressbar.hitTest(self, x);
        if (searchbox.hitTest(self, x, y)) |h| return h;
        return .none;
    }
    if (self.view_opts.status_bar and y >= self.height - status_h) {
        for ([_]bool{ false, true }) |icons| {
            const r = statusViewRect(self, icons);
            if (x >= r.left and x < r.right and y >= r.top and y < r.bottom) return .{ .status_view = icons };
        }
    }
    if (y < self.height - self.statusH()) {
        const nw = self.nav.width;
        if (x >= nw - navpane.grip and x < nw + navpane.grip) return .splitter;
        if (x < nw) return navpane.hitTest(self, x, y);
        if (preview_mod.hitTest(self, x)) |h| return h;
        if (split_mod.hitTest(self, x)) |h| return h;
    }
    if (y < self.listTop()) {
        if (x >= self.contentRight()) return .none;
        const nr = self.nameRight();
        if (self.view == .details) {
            for (0..self.columns.n) |b| {
                if (@abs(x - self.columns.left(nr, b)) <= 4) return .{ .header_split = @intCast(b) };
            }
        }
        var i = self.columns.n;
        while (i > 0) {
            i -= 1;
            if (x >= self.columns.left(nr, i)) {
                const c: u8 = @intCast(i + 1);
                if (colfilter.dropHit(self, c, x, @min(self.colRect(i).right, self.contentRight()) - 2)) return .{ .header_drop = c };
                return .{ .header = c };
            }
        }
        if (colfilter.dropHit(self, 0, x, nr)) return .{ .header_drop = 0 };
        return .{ .header = 0 };
    }
    if (y < self.listTop() + self.listHeight()) {
        if (grid.horizontal(self)) {
            if (y >= self.listTop() + self.listHeight() - grid.hbar_h and x >= self.listLeft() and x < self.contentRight() and self.thumbRect(false) != null) return .scrollbar;
        } else if (x >= self.contentRight() and self.thumbRect(false) != null) return .scrollbar;
        if (groupview.active(self)) {
            switch (groupview.at(self, y - self.listTop() + self.scroll)) {
                .header => |gi| return .{ .group = gi },
                .blank => return .list_blank,
                .line => |ln| {
                    if (self.view != .details) return grid.hitLine(self, x, y, ln.first, ln.end);
                    return .{ .row = ln.first };
                },
            }
        }
        if (self.view != .details) return grid.hit(self, x, y);
        const row_f = (y - self.listTop() + self.scroll) / row_h;
        const row: u32 = @intFromFloat(@max(0, row_f));
        return if (row < self.rowCount()) .{ .row = row } else .list_blank;
    }
    return .none;
}

pub fn currentHit(self: *const App) Hit {
    return if (self.mouse_in) self.hitTest(self.mouse_x, self.mouse_y) else .none;
}

// ======================================================================== 选择 / 键盘

fn rowIdx(self: *const App, row: u32) u32 {
    return self.list.order.items[row];
}

pub fn keyDown(vk: i32) bool {
    return win32.GetKeyState(vk) < 0;
}

fn clearSelection(self: *App) void {
    self.selected.unsetAll();
}

pub fn selectOnly(self: *App, row: u32) void {
    self.selected.unsetAll();
    self.selected.set(self.rowIdx(row));
    self.focus = row;
    self.anchor = row;
}

/// 点组标题：选中这一组（按住 Ctrl 加到原有选择里），焦点放到组里第一项。
fn selectGroup(self: *App, gi: u32, additive: bool) void {
    if (!groupview.active(self) or gi >= self.groups.items.len) return;
    const r = groupview.rows(self, gi);
    self.selectRange(r.start, r.end - 1, additive);
    self.focus = r.start;
    self.anchor = r.start;
}

/// 选中 [a, b]（显示行，含两端）。`additive` = 按住 Ctrl，保留原有选择。
fn selectRange(self: *App, a: u32, b: u32, additive: bool) void {
    if (!additive) self.selected.unsetAll();
    var r = @min(a, b);
    while (r <= @max(a, b)) : (r += 1) self.selected.set(self.rowIdx(r));
}

fn selectAll(self: *App) void {
    if (self.list.rows() == 0) return;
    if (self.list.rows() == self.list.len()) {
        self.selected.setRangeValue(.{ .start = 0, .end = self.list.len() }, true);
    } else for (self.list.order.items) |i| self.selected.set(i); // 被隐藏的项不选

    self.invalidate();
}

/// 反向选择（资源管理器“主页”里的命令）：只翻转看得见的项，被隐藏的项保持不选。
fn invertSelection(self: *App) void {
    for (self.list.order.items) |i| self.selected.toggle(i);
    self.invalidate();
}

/// 鼠标点击一行：普通点击只选这一行，Ctrl 切换，Shift 从起点选到这里（可与 Ctrl 组合）。
fn clickRow(self: *App, row: u32, ctrl: bool, shift: bool) void {
    if (shift) {
        self.selectRange(self.anchor orelse row, row, ctrl);
        self.focus = row;
    } else if (ctrl) {
        self.selected.toggle(self.rowIdx(row));
        self.focus = row;
        self.anchor = row;
    } else {
        self.selectOnly(row);
    }
}

/// 方向键 / 翻页：和资源管理器一样，Shift 扩展选择，Ctrl 只移动焦点（再按 Ctrl+空格选中）。
fn moveSel(self: *App, delta: i64) void {
    const n = self.rowCount();
    if (n == 0) return;
    const cur: i64 = if (self.focus) |s| s else -1;
    const row: u32 = @intCast(std.math.clamp(cur + delta, 0, @as(i64, n) - 1));
    if (keyDown(win32.VK_SHIFT)) {
        self.selectRange(self.anchor orelse row, row, keyDown(win32.VK_CONTROL));
        self.focus = row;
    } else if (keyDown(win32.VK_CONTROL)) {
        self.focus = row;
    } else {
        self.selectOnly(row);
    }
    self.ensureVisible();
    self.invalidate();
}

/// ↑ / ↓ 移动几行：详细信息视图一行，图标视图一排（分组时按位置找上 / 下一排的同一列）。
fn verticalStep(self: *const App, down: bool) i64 {
    if (self.view == .details or grid.horizontal(self)) return if (down) 1 else -1;
    if (groupview.active(self)) {
        if (self.focus) |f| {
            const t = groupview.verticalTarget(self, f, down) orelse return 0;
            return @as(i64, t) - @as(i64, f);
        }
    }
    const n: i64 = grid.cols(self);
    return if (down) n else -n;
}

fn pageRows(self: *const App) i64 {
    if (grid.horizontal(self)) {
        const cols_seen = @max(1, @as(i64, @intFromFloat(self.viewExtent() / self.lineH())) - 1);
        return cols_seen * grid.perCol(self);
    }
    const lines = @max(1, @as(i64, @intFromFloat(self.listHeight() / self.lineH())) - 1);
    return if (self.view == .details) lines else lines * grid.cols(self);
}

/// 输入法外的“按键查找”：快速连续输入的字符组成前缀，跳到第一个匹配的条目。
fn typeAhead(self: *App, ch: u16, time: u32) void {
    if (time -% self.typeahead_time > 1000) self.typeahead_len = 0;
    self.typeahead_time = time;
    if (self.typeahead_len < self.typeahead.len) {
        self.typeahead[self.typeahead_len] = ch;
        self.typeahead_len += 1;
    }
    const prefix = self.typeahead[0..self.typeahead_len];
    const n = self.rowCount();
    if (n == 0) return;
    // 从当前位置开始找；单字符重复按时跳到下一个
    const start: u32 = if (self.focus) |s| (if (self.typeahead_len == 1) (s + 1) % n else s) else 0;
    var k: u32 = 0;
    while (k < n) : (k += 1) {
        const row = (start + k) % n;
        const name = self.list.baseName(self.list.order.items[row]);
        if (name.len >= prefix.len and startsWithIgnoreCase(name, prefix)) {
            self.selectOnly(row);
            self.ensureVisible();
            self.invalidate();
            return;
        }
    }
}

pub fn startsWithIgnoreCase(s: []const u16, prefix: []const u16) bool {
    for (s[0..prefix.len], prefix) |a, b| {
        const fa = if (a < 128) std.ascii.toLower(@intCast(a)) else a;
        const fb = if (b < 128) std.ascii.toLower(@intCast(b)) else b;
        if (fa != fb) return false;
    }
    return true;
}

fn onKey(self: *App, vk: usize) !void {
    const ctrl = keyDown(win32.VK_CONTROL);
    const shift = keyDown(win32.VK_SHIFT);
    // 快速预览：空格打开 / 关上，Esc 关上；开着时方向键照常换焦点，预览跟着走。
    // 正在按键查找（1 秒内敲过字）时空格是名字的一部分，不打开
    if (vk == ' ' and !ctrl and !shift and !keyDown(win32.VK_MENU)) {
        const typing = self.typeahead_len > 0 and @as(u32, @bitCast(win32.GetMessageTime())) -% self.typeahead_time <= 1000;
        if (preview_mod.peeking(self) or (!typing and self.focus != null and self.path.items.len > 0)) {
            if (preview_mod.peeking(self)) preview_mod.closePeek(self) else preview_mod.openPeek(self);
            self.eat_space = true;
            return;
        }
    }
    if (vk == win32.VK_ESCAPE and preview_mod.peeking(self)) return preview_mod.closePeek(self);
    // Ctrl+Shift+1 / 2 / 3 / 4 / 5 / 6 / 7 / 8：超大 / 大 / 中等 / 小图标 / 列表 / 详细信息 / 平铺 / 内容（资源管理器的快捷键）
    if (ctrl and shift) switch (vk) {
        'P' => return palette_mod.openPalette(self),
        'C' => return self.copyPath(),
        '1' => return grid.setView(self, .xlarge),
        '2' => return grid.setView(self, .large),
        '3' => return grid.setView(self, .medium),
        '4' => return grid.setView(self, .small),
        '6' => return grid.setView(self, .details),
        '5' => return grid.setView(self, .list),
        '7' => return grid.setView(self, .tiles),
        '8' => return grid.setView(self, .content),
        else => {},
    };
    if (ctrl) switch (vk) {
        'A' => return self.selectAll(),
        'C' => return self.invokeOnSelection("copy"),
        'X' => return self.invokeOnSelection("cut"),
        'V' => return self.pasteHere(),
        'L' => return addressbar.beginEdit(self),
        'F' => return searchbox.beginEdit(self),
        'E' => return if (shift) self.expandNavToCurrent() else searchbox.beginEdit(self),
        'T' => return if (shift) tabs_mod.reopenClosed(self) else tabs_mod.openCurrent(self),
        'W' => return tabs_mod.close(self, self.tabs.active),
        win32.VK_TAB => return tabs_mod.cycle(self, if (shift) -1 else 1),
        '1'...'8' => return tabs_mod.activate(self, vk - '1'),
        '9' => return tabs_mod.activate(self, tabs_mod.count(self) - 1),
        'N' => return if (shift) self.newFolder() else self.newWindow(),
        'H' => return self.runCommand(.toggle_hidden),
        'R' => return self.refresh(),
        'Z' => return undo_mod.undo(self),
        'Y' => return undo_mod.redo(self),
        win32.VK_OEM_5 => return split_mod.toggle(self), // Ctrl+\
        ' ' => if (self.focus) |row| {
            self.selected.toggle(self.rowIdx(row));
            self.anchor = row;
            return self.invalidate();
        },
        else => {},
    };
    switch (vk) {
        win32.VK_DELETE => if (shift) self.deletePermanently() else self.recycleSelection(),
        win32.VK_F2 => self.beginRename(),
        fullscreen.VK_F11 => fullscreen.toggle(self),
        win32.VK_F4 => addressbar.beginEdit(self),
        win32.VK_F3 => searchbox.beginEdit(self),
        win32.VK_ESCAPE => {
            if (self.search.active) return searchbox.clear(self);
            self.clearSelection();
            self.invalidate();
        },
        win32.VK_UP => self.moveSel(self.verticalStep(false)),
        win32.VK_DOWN => self.moveSel(self.verticalStep(true)),
        // 列表视图按列排：左右是隔一列（同一行的上一个 / 下一个）
        win32.VK_LEFT => if (grid.horizontal(self)) self.moveSel(-@as(i64, grid.perCol(self))) else if (self.view != .details) self.moveSel(-1),
        win32.VK_RIGHT => if (grid.horizontal(self)) self.moveSel(grid.perCol(self)) else if (self.view != .details) self.moveSel(1),
        win32.VK_PRIOR => self.moveSel(-self.pageRows()),
        win32.VK_NEXT => self.moveSel(self.pageRows()),
        win32.VK_HOME => self.moveSel(std.math.minInt(i32)),
        win32.VK_END => self.moveSel(std.math.maxInt(i32)),
        win32.VK_RETURN => try self.openSelected(),
        win32.VK_BACK => try self.goUp(),
        win32.VK_F5 => if (shift) self.transferToOther(false) else try self.refresh(),
        win32.VK_F6 => if (shift) self.transferToOther(true),
        win32.VK_TAB => split_mod.focusOther(self),
        else => {},
    }
}

fn onSysKey(self: *App, vk: usize) !bool {
    switch (vk) {
        win32.VK_RETURN => self.invokeOnSelection("properties"), // Alt+Enter
        win32.VK_LEFT => try self.goBack(),
        win32.VK_RIGHT => try self.goForward(),
        win32.VK_UP => try self.goUp(),
        'D' => addressbar.beginEdit(self), // Alt+D
        // Alt+P 预览窗格，Alt+Shift+P 详细信息窗格（和资源管理器一样）
        'P' => preview_mod.toggleMode(self, if (keyDown(win32.VK_SHIFT)) .details else .preview),
        else => return false,
    }
    return true;
}

// ======================================================================== 鼠标

/// 从窗口实际的客户区尺寸更新 DIP 宽高（创建窗口期间收到的 WM_SIZE 可能早于 DPI 确定）。
fn syncClientSize(self: *App) void {
    var rc: win32.RECT = undefined;
    if (!win32.GetClientRect(self.hwnd, &rc).toBool()) return;
    self.width = self.toDip(rc.right - rc.left);
    self.height = self.toDip(rc.bottom - rc.top);
    self.clampScroll();
}

pub fn toDip(self: *const App, px: anytype) f32 {
    return @as(f32, @floatFromInt(px)) * 96.0 / self.dpi;
}

fn onMouseMove(self: *App, x: f32, y: f32) void {
    searchsuggest.onMouseMove(self, x, y);
    if (!self.mouse_in) {
        // 要收到 WM_MOUSELEAVE 必须每次进入时重新登记
        var tme: win32.TRACKMOUSEEVENT = .{ .dwFlags = win32.TME_LEAVE, .hwndTrack = self.hwnd };
        _ = win32.TrackMouseEvent(&tme);
        self.mouse_in = true;
    }
    self.mouse_x = x;
    self.mouse_y = y;
    if (marquee.active(self)) return marquee.move(self, x, y);
    if (self.drag_grab) |grab| {
        self.dragThumbTo((if (grid.horizontal(self)) x else y) - grab);
        return;
    }
    if (self.nav.bar_grab) |grab| return navpane.dragThumbTo(self, y - grab);
    if (self.split.drag != null) {
        split_mod.dragTo(self, x);
        return;
    }
    if (self.col_drag) |d| {
        self.columns.dragSplit(d.b, d.w0, x - d.x0, d.room);
        self.invalidate();
        return;
    }
    if (tabs_mod.dragTo(self, x)) return;
    if (self.preview.drag != null) {
        preview_mod.dragTo(self, x);
        self.clampScroll();
        return;
    }
    if (self.drag_arm) |a| {
        const cx: f32 = @floatFromInt(win32.GetSystemMetrics(win32.SM_CXDRAG));
        const cy: f32 = @floatFromInt(win32.GetSystemMetrics(win32.SM_CYDRAG));
        if (@abs(x - a.x) * self.dpi / 96 > cx or @abs(y - a.y) * self.dpi / 96 > cy) {
            self.drag_arm = null;
            self.click_pending = null;
            self.open_pending = null;
            _ = win32.ReleaseCapture();
            self.startDragOut(a.right);
        }
        return;
    }
    if (self.nav.drag) |grab| {
        // 文件列表至少留 320 DIP
        const max = @max(navpane.min_w, @min(navpane.max_w, self.filesRight() - 320));
        self.nav.width = std.math.clamp(x - grab, navpane.min_w, max);
        self.invalidate();
        return;
    }
    // 只有悬停目标变化时才重绘，鼠标在同一行里移动不产生任何绘制
    const hit = self.hitTest(x, y);
    if (!std.meta.eql(hit, self.last_hit)) {
        self.last_hit = hit;
        infotip.onHover(self, hit);
        self.invalidate();
    }
}

fn onMouseLeave(self: *App) void {
    infotip.hide(self);
    self.mouse_in = false;
    self.last_hit = .none;
    self.invalidate();
}

fn dragThumbTo(self: *App, thumb_top: f32) void {
    const t = self.thumbRect(true) orelse return;
    const inset: f32 = 3;
    if (grid.horizontal(self)) {
        // thumb_top 在这里是滑块的左边
        const track_w = self.contentRight() - inset - (self.listLeft() + inset);
        const range_w = track_w - (t.right - t.left);
        if (range_w <= 0) return;
        const frac = std.math.clamp((thumb_top - self.listLeft() - inset) / range_w, 0, 1);
        self.jumpTo(frac * self.maxScroll());
        self.invalidate();
        return;
    }
    const track_h = self.listHeight() - 2 * inset;
    const range = track_h - (t.bottom - t.top);
    if (range <= 0) return;
    const frac = std.math.clamp((thumb_top - self.listTop() - inset) / range, 0, 1);
    self.jumpTo(frac * self.maxScroll());
    self.invalidate();
}

fn onMouseDown(self: *App, x: f32, y: f32) void {
    if (self.menu_crumb_job != null and self.hitTest(x, y) != .crumb_chev) addressbar.cancelChild(self);
    if (palette_mod.onMouseDown(self, x, y)) return;
    if (searchsuggest.onMouseDown(self, x, y)) return;
    if (transfer.onMouseDown(self, x, y)) return;
    self.endRename(true); // 点到编辑框外面 = 提交（资源管理器的行为）
    self.kb_cues = false;
    self.mouse_x = x;
    self.mouse_y = y;
    var hit = self.hitTest(x, y);
    if (hit == .pane_other) {
        split_mod.focusOther(self);
        hit = self.hitTest(x, y);
    }
    switch (hit) {
        .button => |b| {
            if (!self.buttonEnabled(b)) return;
            self.pressed = b;
            _ = win32.SetCapture(self.hwnd);
        },
        .header => |c| if (c == 0 and self.view_opts.check_boxes and x < self.listLeft() + pad + check_slot - 4) {
            // 名称标题前的复选框：全选 / 全不选
            if (self.rowCount() > 0 and self.selected.count() == self.rowCount()) self.clearSelection() else self.selectAll();
        } else if (c == 0) self.setSort(.name) else if (columns_mod.sortKey(self.columns.cols[c - 1].kind)) |k| self.setSort(k) else self.setNotice("按“{f}”排序还不支持", .{std.unicode.fmtUtf16Le(self.colLabel(self.columns.cols[c - 1].kind))}, false),
        .header_drop => |c| {
            // 菜单出现在这个列标题下面
            const right = if (c == 0) self.nameRight() else @min(self.colRect(c - 1).right, self.contentRight()) - 2;
            var pt: win32.POINT = .{ .x = @intFromFloat((right - colfilter.drop_w) * self.dpi / 96), .y = @intFromFloat(self.listTop() * self.dpi / 96) };
            _ = win32.ClientToScreen(self.hwnd, &pt);
            colfilter.showMenu(self, c, pt);
        },
        .header_split => |b| {
            const room = @max(0, self.nameRight() - (self.listLeft() + self.lead() + name_min_w));
            self.col_drag = .{ .b = b, .x0 = x, .w0 = self.columns.widths(), .room = room };
            _ = win32.SetCapture(self.hwnd);
        },
        .row => |row| {
            const ctrl = keyDown(win32.VK_CONTROL);
            const shift = keyDown(win32.VK_SHIFT);
            if (!shift and self.onCheckBox(row, x, y)) {
                // 点复选框 = Ctrl+单击：只切换这一项，别的选择不动
                self.clickRow(row, true, false);
            } else if (!ctrl and !shift and self.view_opts.single_click) {
                // 单击打开：按下时选中，松开时打开（中间拖出去了就是拖放，不打开）
                self.clickRow(row, false, false);
                self.open_pending = row;
            } else if (!ctrl and !shift and self.selected.isSet(self.rowIdx(row))) {
                self.focus = row;
                self.click_pending = row;
            } else self.clickRow(row, ctrl, shift);
            if (self.path.items.len > 0 and !self.flatView() and !zipview.active(self)) {
                self.drag_arm = .{ .x = x, .y = y };
                _ = win32.SetCapture(self.hwnd);
            }
        },
        .list_blank => marquee.begin(self, x, y, keyDown(win32.VK_CONTROL), keyDown(win32.VK_SHIFT)),
        .group => |gi| self.selectGroup(gi, keyDown(win32.VK_CONTROL)),
        .scrollbar => {
            const t = self.thumbRect(true).?;
            const hz = grid.horizontal(self);
            const along = if (hz) x else y;
            const lo = if (hz) t.left else t.top;
            const hi = if (hz) t.right else t.bottom;
            if (along >= lo and along < hi) {
                self.drag_grab = along - lo;
                _ = win32.SetCapture(self.hwnd);
            } else {
                // 点轨道空白处：翻一页（和系统滚动条一致）
                const page = self.viewExtent() - self.lineH();
                self.scroll_target += if (along < lo) -page else page;
                self.clampScroll();
                self.startScrollAnimation();
            }
        },
        .address, .crumb, .crumb_chev, .crumb_overflow => addressbar.onMouseDown(self, hit),
        .nav_row, .nav_toggle, .nav_scrollbar => navpane.onMouseDown(self, hit),
        .splitter => {
            self.nav.drag = x - self.nav.width;
            _ = win32.SetCapture(self.hwnd);
        },
        .nav_blank => {},
        .tab, .tab_close, .tab_new => tabs_mod.onMouseDown(self, hit),
        .search_box, .search_clear => searchbox.onMouseDown(self, hit),
        .cmd => |c| cmdbar.onMouseDown(self, c),
        .status_view => |icons| grid.setView(self, if (icons) .large else .details),
        .split_toggle => split_mod.toggle(self),
        .pane_split => split_mod.startDrag(self, x),
        .preview_toggle => preview_mod.toggle(self),
        .preview_split => preview_mod.startDrag(self, x),
        .preview => if (self.preview.mode == .details) {
            _ = detailspane.onClick(self, x, y);
        },
        .pane_other, .none => {},
    }
    self.invalidate();
}

/// 右键按下：点在未选中的行上就只选它（和资源管理器一致），点在空白处清空选择。
fn onRightDown(self: *App, x: f32, y: f32) void {
    addressbar.cancelChild(self);
    if (self.hitTest(x, y) == .pane_other) split_mod.focusOther(self);
    switch (self.hitTest(x, y)) {
        .row => |row| {
            if (!self.selected.isSet(self.rowIdx(row))) self.selectOnly(row) else self.focus = row;
            // 按住右键拖出去：放下时由目标弹出“复制 / 移动 / 创建快捷方式”菜单；没拖动就松开照常弹右键菜单
            if (self.path.items.len > 0 and !self.flatView() and !zipview.active(self)) {
                self.drag_arm = .{ .x = x, .y = y, .right = true };
                _ = win32.SetCapture(self.hwnd);
            }
        },
        .list_blank => self.clearSelection(),
        else => {},
    }
    self.invalidate();
}

fn onMouseUp(self: *App, x: f32, y: f32) void {
    self.drag_arm = null;
    marquee.end(self);
    if (self.click_pending) |row| {
        self.click_pending = null;
        if (row < self.rowCount()) self.clickRow(row, false, false);
    }
    if (self.open_pending) |row| {
        self.open_pending = null;
        const now = self.hitTest(x, y);
        if (now == .row and now.row == row and row < self.rowCount()) {
            _ = win32.ReleaseCapture();
            self.openSelected() catch |e| self.report(e);
            return;
        }
    }
    _ = tabs_mod.dropOut(self, y);
    defer {
        self.pressed = null;
        self.drag_grab = null;
        self.nav.drag = null;
        self.nav.bar_grab = null;
        self.split.drag = null;
        self.preview.drag = null;
        self.tabs.drag = null;
        if (self.col_drag != null) {
            self.col_drag = null;
            self.saveColumns();
        }
        _ = win32.ReleaseCapture();
        self.invalidate();
    }
    if (self.pressed) |b| {
        const hit = self.hitTest(x, y);
        if (hit == .button and hit.button == b) self.pressButton(b) catch |e| self.report(e);
    }
}

fn onWheel(self: *App, delta: i16) void {
    self.endRename(true); // 编辑框不跟着滚动，和资源管理器一样先提交
    var lines: u32 = 3;
    _ = win32.SystemParametersInfoW(win32.SPI_GETWHEELSCROLLLINES, 0, &lines, 0);
    if (self.mouse_in and self.mouse_x < self.nav.width and self.mouse_y > chrome_h) {
        return navpane.onWheel(self, @as(f32, @floatFromInt(delta)) / win32.WHEEL_DELTA * @as(f32, @floatFromInt(lines)));
    }
    const notches = @as(f32, @floatFromInt(delta)) / win32.WHEEL_DELTA;
    if (keyDown(win32.VK_CONTROL) and self.mouse_y > chrome_h) {
        // Ctrl+滚轮：换视图大小（资源管理器的做法）
        return grid.zoom(self, notches > 0);
    }
    // 图标视图一格一排地滚
    const dy = -notches * (if (self.view == .details) @as(f32, @floatFromInt(lines)) * row_h else self.lineH());
    if (self.mouse_in and self.mouse_y > chrome_h and self.hitTest(self.mouse_x, self.mouse_y) == .preview) {
        return preview_mod.onWheel(self, notches);
    }
    if (self.mouse_in and self.mouse_y > chrome_h and self.hitTest(self.mouse_x, self.mouse_y) == .pane_other) {
        return split_mod.wheelOther(self, dy);
    }
    self.scroll_target += dy;
    self.clampScroll();
    self.startScrollAnimation();
}

fn startScrollAnimation(self: *App) void {
    if (self.scroll == self.scroll_target) return;
    self.last_frame_qpc = qpc();
    self.invalidate();
}

/// 每帧把 scroll 指数逼近 scroll_target（与帧率无关）。返回 true 表示还需要下一帧。
/// HwndRenderTarget 默认在 EndDraw 时等垂直同步（PRESENT_OPTIONS_NONE），
/// 所以“画完再 Invalidate”自然就是按显示器刷新率出帧，不需要定时器。
fn stepScrollAnimation(self: *App) bool {
    if (self.scroll == self.scroll_target) return false;
    const now = qpc();
    var freq: i64 = 1;
    _ = ntdll.RtlQueryPerformanceFrequency(&freq);
    const dt = std.math.clamp(@as(f32, @floatFromInt(now - self.last_frame_qpc)) / @as(f32, @floatFromInt(freq)), 0, 0.05);
    self.last_frame_qpc = now;
    const diff = self.scroll_target - self.scroll;
    if (@abs(diff) < 0.5) {
        self.scroll = self.scroll_target;
        return false;
    }
    self.scroll += diff * (1 - @exp(-dt / scroll_tau));
    return true;
}

pub fn qpc() i64 {
    var v: i64 = 0;
    _ = ntdll.RtlQueryPerformanceCounter(&v);
    return v;
}

pub fn report(self: *App, err: anyerror) void {
    // 导航失败之类的错误显示在状态栏，不弹框打断用户。
    self.status = .{ .failed = switch (err) {
        error.NameTooLong => error.NameTooLong,
        error.OutOfMemory => error.OutOfMemory,
        else => error.Unexpected,
    } };
    self.invalidate();
}

pub fn invalidate(self: *App) void {
    _ = win32.InvalidateRect(self.hwnd, null, .FALSE);
}

// ======================================================================== 文件操作

pub const WM_DIR_CHANGED = win32.WM_APP + 2;
const WM_DELETE_DONE = win32.WM_APP + 3;
const WM_RENAME_END = win32.WM_APP + 4;
const WM_COPY_DONE = win32.WM_APP + 5;
pub const timer_refresh: usize = 1;
const timer_progress: usize = 2;
/// 没有状态栏时浮起来的提示几秒后消失
const timer_notice: usize = 12;
/// 目录变化通知合并窗口：批量复制时一秒钟可能有几千条通知，合并成一次重扫。
pub const refresh_debounce_ms = 150;

pub fn setNotice(self: *App, comptime fmt: []const u8, args: anytype, is_error: bool) void {
    var tmp: [512]u8 = undefined;
    const s = i18n.bufPrint(&tmp, fmt, args) catch tmp[0..0];
    self.notice.clearRetainingCapacity();
    const w = self.notice.addManyAsSlice(self.gpa, s.len) catch return;
    const n = std.unicode.utf8ToUtf16Le(w, s) catch 0;
    self.notice.shrinkRetainingCapacity(n);
    self.notice_is_error = is_error;
    if (!self.view_opts.status_bar) _ = win32.SetTimer(self.hwnd, timer_notice, if (is_error) 8000 else 4000, null);
    self.invalidate();
}

/// 第 `idx` 个条目的完整路径，以 0 结尾。驱动器视图里 "C:" → "C:\"。
pub fn fullPathZ(self: *const App, buf: *[core.path.max_len + 1]u16, idx: u32) ?[:0]const u16 {
    // 压缩包里的条目不是文件系统上的文件：预览、属性、Shell 菜单都不适用（SFTP 服务器上的也一样）
    if (zipview.active(self) or sftpview.active(self)) return null;
    if (libview.active(self) and !libview.inLibrary(self)) return null;
    if (networkview.active(self)) {
        const r = networkview.uncOf(self, buf[0..core.path.max_len], idx) orelse return null;
        buf[r.len] = 0;
        return buf[0..r.len :0];
    }
    if (self.fullNames()) {
        const r = self.list.name(idx);
        if (r.len >= buf.len) return null;
        @memcpy(buf[0..r.len], r);
        buf[r.len] = 0;
        return buf[0..r.len :0];
    }
    if (binview.active(self)) {
        const r = binview.itemPath(self, idx) orelse return null;
        @memcpy(buf[0..r.len], r);
        buf[r.len] = 0;
        return buf[0..r.len :0];
    }
    const name = self.list.name(idx);
    if (drivesview.active(self) and !devview.isDeviceRow(name)) {
        buf[0] = name[0];
        buf[1] = ':';
        buf[2] = '\\';
        buf[3] = 0;
        return buf[0..3 :0];
    }
    // 此电脑里的设备：“此电脑\设备名”
    const dir = if (drivesview.active(self)) devview.computer else self.path.items;
    const full = core.path.join(buf[0..core.path.max_len], dir, name) catch return null;
    buf[full.len] = 0;
    return buf[0..full.len :0];
}

pub fn currentPathZ(self: *const App, buf: *[core.path.max_len + 1]u16) ?[:0]const u16 {
    const p = self.path.items;
    if (p.len == 0 or p.len >= buf.len) return null;
    @memcpy(buf[0..p.len], p);
    buf[p.len] = 0;
    return buf[0..p.len :0];
}

fn collectSelection(self: *const App, set: *shell.ItemSet) !void {
    if (devview.active(self)) return devview.collect(self, set);
    // Shell 的菜单、复制、属性按第一项的父文件夹去找其余各项：跨文件夹的选中项会被当成那个文件夹里的同名项
    if (self.fullNames() and !libview.sameParent(self)) return error.MixedFolders;
    const buf = try self.gpa.create([core.path.max_len + 1]u16);
    defer self.gpa.destroy(buf);
    var it = self.selected.iterator(.{});
    while (it.next()) |idx| {
        const p = self.fullPathZ(buf, @intCast(idx)) orelse continue;
        try set.add(self.gpa, p);
    }
}

pub fn shellFailed(self: *App, what: []const u8, e: anyerror) void {
    if (e == error.MixedFolders) return self.setNotice("选中的项目在不同的文件夹里，{s}一次只能对同一个文件夹里的项目做", .{what}, true);
    // 用户在 Shell 自己的对话框里点了“取消”：HRESULT_FROM_WIN32(ERROR_CANCELLED)，不算错误
    if (e == error.ComCallFailed and @as(u32, @bitCast(@import("../platform/win/com.zig").last_hr)) == 0x800704C7) return;
    self.setNotice("{s}失败（{t}，HRESULT 0x{x}）", .{ what, e, @as(u32, @bitCast(@import("../platform/win/com.zig").last_hr)) }, true);
}

/// 对选中项执行一个 Shell 动词：copy / cut / delete（回收站，带系统确认框）/ properties。
pub fn invokeOnSelection(self: *App, comptime verb: [:0]const u8) void {
    if (self.selected.count() == 0) return;
    // 回收站里的条目是 $R… 文件：只给看属性，复制 / 剪切出去名字会是 $R…
    if (binview.active(self) and !std.mem.eql(u8, verb, "properties")) return;
    if (zipview.active(self)) return zipview.readOnly(self);
    if (sftpview.active(self)) {
        if (std.mem.eql(u8, verb, "copy")) return sftpview.copyOut(self);
        if (std.mem.eql(u8, verb, "delete")) return sftpview.delete(self);
        if (std.mem.eql(u8, verb, "cut")) return self.setNotice("服务器上的文件不能剪切：先复制（Ctrl+C）下来，再删掉服务器上的", .{}, false);
        return;
    }
    // 驱动器视图里只允许“复制”和“属性”，不对整个盘执行删除 / 剪切
    if ((drivesview.active(self) or netview.active(self)) and !(std.mem.eql(u8, verb, "copy") or std.mem.eql(u8, verb, "properties"))) return;
    self.endRename(true);
    var set: shell.ItemSet = .{};
    defer set.deinit(self.gpa);
    self.collectSelection(&set) catch |e| return self.shellFailed(verb, e);
    const cm = set.contextMenu(self.gpa, self.hwnd) catch |e| return self.shellFailed(verb, e);
    defer cm.release();
    shell.invokeVerb(cm, self.hwnd, verb, 0) catch |e| return self.shellFailed(verb, e);
    devview.afterVerb(self);
}

/// 粘贴（Ctrl+V）。按 CI 实测（src/bench.zig 第 4、5 节）分两条路：
///   * 来源都在同一个文件夹的复制，以及同一个卷内的剪切：自己做。复制用并行复制（5000 个小文件比
///     资源管理器快约 5.7 倍；单个大文件交给系统的 CopyFile2），剪切逐个 MoveFileExW。同名冲突用自己的
///     对话框（替换 / 跳过 / 保留两者），粘贴回来源文件夹起“- 副本”名字，右下角进度面板可暂停 / 取消，
///     撤销记自己的。
///   * 其余情况（来源分散在几个文件夹、剪贴板里不是文件、复制进自己的子文件夹、跨卷移动、
///     移动时文件夹和文件夹同名）：交给 Shell 的 paste 动词，由系统处理。
fn pasteHere(self: *App) void {
    if (zipview.active(self)) return zipview.readOnly(self);
    if (sftpview.active(self)) return sftpview.paste(self);
    if (devview.active(self)) {
        self.endRename(true);
        return devview.paste(self);
    }
    if (self.writeDir() == null) {
        if (libview.inLibrary(self)) self.setNotice("这个库还没有默认保存位置：先在“管理库”里添加一个文件夹", .{}, true);
        return;
    }
    self.endRename(true);
    if (self.tryFastPaste()) return;
    self.shellPaste();
}

/// 自己复制成功启动返回 true；不满足条件返回 false（由 Shell 处理）。
fn tryFastPaste(self: *App) bool {
    const job = self.gpa.create(CopyJob) catch return false;
    job.* = .{ .gpa = self.gpa, .hwnd = self.hwnd };
    if (!self.readClipboardCopy(job)) {
        job.destroy();
        return false;
    }
    return self.launchJob(job);
}

/// 任务填好了：有同名冲突先问（自己的对话框，替换 / 跳过 / 保留两者），没有就直接开始。
fn launchJob(self: *App, job: *CopyJob) bool {
    if (job.n_conflicts > 0) {
        transfer.ask(self, job);
        return true;
    }
    return self.startJob(job);
}

/// 冲突对话框选好了（null = 取消）。
pub fn onConflictChoice(self: *App, job: *CopyJob, choice: ?transfer.Choice) void {
    const c = choice orelse return job.destroy();
    switch (c) {
        .replace => job.exists = .overwrite,
        .skip => job.exists = .skip,
        .keep_both => job.keep_both = true,
        .decide => unreachable, // 第二页选完走 onConflictEach
    }
    const verb: []const u8 = if (job.move) i18n.t("移动") else i18n.t("复制");
    if (!self.startJob(job)) self.setNotice("没能开始{s}（内存不足或起不了后台线程）", .{verb}, true);
}

/// 冲突对话框第二页选好了：每个同名文件只勾左边 = 替换，只勾右边 = 跳过，两边都勾 = 保留两者。
/// 跳过的项直接从任务里拿掉；其余同名的按“替换”交给 fastcopy，保留两者的起新名字。
pub fn onConflictEach(self: *App, job: *CopyJob, rows: []const transfer.Row) void {
    for (rows) |r| {
        if (r.keep_src and r.keep_dst) {
            job.flags[r.idx].both = true;
        } else if (!r.keep_src) job.flags[r.idx].skip = true;
    }
    var k: usize = 0;
    for (job.names, 0..) |name, i| {
        if (job.flags[i].skip) {
            job.gpa.free(name);
            continue;
        }
        job.names_buf[k] = name;
        job.flags[k] = job.flags[i];
        k += 1;
    }
    job.names = job.names_buf[0..k];
    job.exists = .overwrite;
    const verb: []const u8 = if (job.move) i18n.t("移动") else i18n.t("复制");
    if (k == 0) {
        job.destroy();
        return self.setNotice("同名的都跳过了，没有要{s}的", .{verb}, false);
    }
    if (!self.startJob(job)) self.setNotice("没能开始{s}（内存不足或起不了后台线程）", .{verb}, true);
}

/// 从剪贴板读要复制的文件。只要有一条不满足自己复制的条件就返回 false。
fn readClipboardCopy(self: *App, job: *CopyJob) bool {
    if (!win32.OpenClipboard(self.hwnd).toBool()) return false;
    defer _ = win32.CloseClipboard();

    // "Preferred DropEffect"：资源管理器剪切时是 DROPEFFECT_MOVE，复制时是 COPY|LINK
    const fmt = win32.RegisterClipboardFormatW(L("Preferred DropEffect"));
    if (fmt != 0) if (win32.GetClipboardData(fmt)) |h| {
        if (win32.GlobalLock(h)) |ptr| {
            const effect = @as(*align(1) const u32, @ptrCast(ptr)).*;
            _ = win32.GlobalUnlock(h);
            job.move = effect & win32.DROPEFFECT_MOVE != 0;
        }
    };
    const hdrop = win32.GetClipboardData(win32.CF_HDROP) orelse return false;
    const count = win32.DragQueryFileW(hdrop, 0xFFFFFFFF, null, 0);
    if (count == 0) return false;
    var arena: std.heap.ArenaAllocator = .init(self.gpa);
    defer arena.deinit();
    const fulls = arena.allocator().alloc([]const u16, count) catch return false;
    var buf: [core.path.max_len + 1]u16 = undefined;
    for (fulls, 0..) |*f, i| {
        const n = win32.DragQueryFileW(hdrop, @intCast(i), &buf, buf.len);
        if (n == 0 or n >= buf.len) return false;
        f.* = arena.allocator().dupe(u16, buf[0..n]) catch return false;
    }
    // 必须在剪贴板仍被锁住、且这些数据已经读完时记录序号（延迟呈现也可能更新序号）。
    if (job.move) {
        const seq = win32.GetClipboardSequenceNumber();
        if (seq != 0) job.cut_clipboard_seq = seq;
    }
    return self.prepareJob(job, fulls, self.writeDir() orelse return false);
}

/// 检查能不能自己复制 / 移动 `fulls`（完整路径）到 `dst` 文件夹，能就把任务填好。
/// 条件：来源都在同一个文件夹、不是复制进自己的子文件夹、移动时同一个卷、移动时没有同名文件夹要合并。
/// 粘贴回来源文件夹时起“- 副本”名字；目标里有同名项记进 `n_conflicts`，开始前先问用户。
/// 任何一条不满足返回 false（交给 Shell，它有自己的对话框和进度窗口）。
fn prepareJob(self: *App, job: *CopyJob, fulls: []const []const u16, dst: []const u16) bool {
    const names = self.gpa.alloc([]u16, fulls.len) catch return false;
    job.names_buf = names;
    job.names = names[0..0];
    job.flags = self.gpa.alloc(CopyJob.Flags, fulls.len) catch return false;
    var dst_buf: [core.path.max_len + 1]u16 = undefined;
    var src_buf: [core.path.max_len + 1]u16 = undefined;
    for (fulls, 0..) |full, i| {
        const dir = core.path.parent(full) orelse return false; // 整个盘
        const name = full[dir.len + @intFromBool(dir[dir.len - 1] != '\\') ..];
        if (name.len == 0 or full.len > core.path.max_len) return false;
        if (job.src_dir.len == 0) {
            job.src_dir = self.gpa.dupe(u16, dir) catch return false;
        } else if (!eqlIgnoreCase(job.src_dir, dir)) return false; // 来源不在同一个文件夹
        // 粘贴回来源文件夹：复制起“- 副本”名字；剪切粘贴回原处什么也不用做，交给系统
        if (eqlIgnoreCase(dir, dst)) {
            if (job.move) return false;
            job.same_folder = true;
        }
        // 复制进自己或自己的子文件夹
        if (dst.len >= full.len and startsWithIgnoreCase(dst, full) and (dst.len == full.len or dst[full.len] == '\\')) return false;
        @memcpy(src_buf[0..full.len], full);
        src_buf[full.len] = 0;
        const sa = win32.GetFileAttributesW(src_buf[0..full.len :0]);
        if (sa == win32.INVALID_FILE_ATTRIBUTES) return false;
        const src_is_dir = sa & win32.FILE_ATTRIBUTE_DIRECTORY != 0 and sa & win32.FILE_ATTRIBUTE_REPARSE_POINT == 0;
        job.flags[i] = .{ .dir = src_is_dir };
        if (!job.same_folder) {
            const target = core.path.join(dst_buf[0..core.path.max_len], dst, name) catch return false;
            dst_buf[target.len] = 0;
            const ta = win32.GetFileAttributesW(dst_buf[0..target.len :0]);
            if (ta != win32.INVALID_FILE_ATTRIBUTES) {
                job.flags[i].conflict = true;
                if (job.n_conflicts == 0) job.first_conflict = i;
                job.n_conflicts += 1;
                if (src_is_dir and ta & win32.FILE_ATTRIBUTE_DIRECTORY != 0) job.conflict_dirs += 1;
            }
        }
        names[i] = self.gpa.dupe(u16, name) catch return false;
        job.names = names[0 .. i + 1];
    }
    // 移动：只有同一个卷才自己做（只改目录项，瞬间完成）；跨卷要复制再删除，交给系统（带进度和冲突处理）
    if (job.move and !sameVolume(job.src_dir, dst)) return false;
    // 移动时把文件夹合并进同名文件夹：交给系统
    if (job.move and job.conflict_dirs > 0) return false;
    job.dst_dir = self.gpa.dupe(u16, dst) catch return false;
    return true;
}

/// 定下每一项在目标里的名字：“- 副本”、“保留两者”的编号，其余和原名一样。
fn resolveDstNames(job: *CopyJob) bool {
    const gpa = job.gpa;
    job.dst_names = gpa.alloc([]u16, job.names.len) catch return false;
    job.dst_count = 0;
    var cand: [256]u16 = undefined;
    var full: [core.path.max_len + 1]u16 = undefined;
    for (job.names, 0..) |name, i| {
        const f = job.flags[i];
        const style = job.nameStyle(i);
        const chosen: []const u16 = if (style) |st| blk: {
            var n: u32 = if (st == .copy) 1 else 2;
            while (n < 10000) : (n += 1) {
                const c = core.copyname.candidate(&cand, name, f.dir, st, n) orelse return false;
                const p = core.path.join(full[0..core.path.max_len], job.dst_dir, c) catch return false;
                full[p.len] = 0;
                if (win32.GetFileAttributesW(full[0..p.len :0]) != win32.INVALID_FILE_ATTRIBUTES) continue;
                // 原样落地的文件名提前保留，不论它出现在这批文件的哪里。
                var taken = false;
                if (!job.same_folder) for (job.names, 0..) |d, j| {
                    if (job.nameStyle(j) == null and sameDestinationName(d, c)) {
                        taken = true;
                        break;
                    }
                };
                if (taken) continue;
                for (job.dst_names[0..job.dst_count]) |d| if (sameDestinationName(d, c)) {
                    taken = true;
                    break;
                };
                if (!taken) break :blk c;
            }
            return false;
        } else name;
        job.dst_names[i] = gpa.dupe(u16, chosen) catch return false;
        job.dst_count = i + 1;
        if (style != null) job.flags[i].renamed = true;
    }
    return true;
}

fn sameDestinationName(a: []const u16, b: []const u16) bool {
    // Windows 文件名不只 ASCII；按系统的序数比较忽略大小写。
    return a.len == b.len and win32.CompareStringOrdinal(a.ptr, @intCast(a.len), b.ptr, @intCast(b.len), .TRUE) == 2; // CSTR_EQUAL
}

/// 启动一个已经填好的复制 / 移动任务（后台线程）。失败时释放任务并返回 false。
fn startJob(self: *App, job: *CopyJob) bool {
    if (!resolveDstNames(job)) {
        job.destroy();
        return false;
    }
    job.t0 = qpc();
    const t = std.Thread.spawn(.{ .stack_size = 256 * 1024 }, CopyJob.run, .{job}) catch {
        job.destroy();
        return false;
    };
    t.detach();
    // 和资源管理器一样，几次粘贴可以同时进行；状态栏显示合计进度
    self.copy_jobs.append(self.gpa, job) catch {};
    _ = win32.SetTimer(self.hwnd, timer_progress, 100, null);
    self.invalidate();
    return true;
}

/// 双栏：把选中项复制 / 移动到另一栏当前的文件夹（双栏文件管理器的 F5 / F6）。
/// 能自己做就走自己的并行复制 / 同卷改名，否则交给 IFileOperation（冲突对话框、进度窗口、可撤销）。
fn transferToOther(self: *App, move: bool) void {
    const verb: []const u8 = if (move) i18n.t("移动") else i18n.t("复制");
    const o = self.split.other orelse return self.setNotice("先打开双栏（Ctrl+\\）", .{}, false);
    const dst = o.state.path.items;
    if (dst.len == 0 or o.state.zip != null or std.mem.eql(u16, dst, binview.path) or isVirtualPath(dst) or core.path.server(dst) != null) return self.setNotice("另一栏不是一个普通文件夹，没法{s}过去", .{verb}, true);
    if (zipview.active(self) or self.flatView() or netview.active(self) or drivesview.active(self)) return self.setNotice("这里的项目没法直接{s}", .{verb}, true);
    if (self.selected.count() == 0) return;
    self.endRename(true);
    var arena: std.heap.ArenaAllocator = .init(self.gpa);
    defer arena.deinit();
    var fulls: std.ArrayList([]const u16) = .empty;
    var buf: [core.path.max_len + 1]u16 = undefined;
    var it = self.selected.iterator(.{});
    while (it.next()) |i| {
        const p = self.fullPathZ(&buf, @intCast(i)) orelse continue;
        fulls.append(arena.allocator(), arena.allocator().dupe(u16, p) catch return) catch return;
    }
    if (fulls.items.len == 0) return;
    const dst_copy = arena.allocator().dupe(u16, dst) catch return;
    if (self.gpa.create(CopyJob)) |job| {
        job.* = .{ .gpa = self.gpa, .hwnd = self.hwnd, .move = move };
        if (self.prepareJob(job, fulls.items, dst_copy)) {
            if (self.launchJob(job)) return;
        } else job.destroy();
    } else |_| {}
    self.shellTransfer(fulls.items, dst_copy, move) catch |e| self.shellFailed(if (move) "move" else "copy", e);
}

/// 双栏“比较两栏”：两边不一样的项选中（只在一边有、较新、大小不同），接着可以 Shift+F5 复制过去。
fn comparePanes(self: *App) void {
    const o = self.split.other orelse return self.setNotice("先打开双栏（Ctrl+\\）", .{}, false);
    const plain = struct {
        fn f(path: []const u16, zip: bool) bool {
            return path.len > 0 and !zip and !std.mem.eql(u16, path, binview.path) and !isVirtualPath(path);
        }
    }.f;
    if (self.search.active or !plain(self.path.items, self.zip != null) or !plain(o.state.path.items, o.state.zip != null))
        return self.setNotice("两栏都得是普通文件夹（不能是搜索结果、回收站或压缩包）", .{}, true);
    self.endRename(true);
    if (self.selected.bit_length < self.list.len()) self.resetSelection() catch return;
    if (o.state.selected.bit_length < o.state.list.len()) {
        o.state.selected.resize(self.gpa, o.state.list.len(), false) catch return;
    }
    self.selected.unsetAll();
    o.state.selected.unsetAll();
    const t0 = qpc();
    const r = core.compare.diff(self.gpa, &self.list, &o.state.list, &self.selected, &o.state.selected) catch |e| return self.report(e);
    const ms = @as(f64, @floatFromInt(nsSince(t0))) / std.time.ns_per_ms;
    // 焦点放到第一个不同的项上
    for (self.list.order.items, 0..) |idx, row| {
        if (self.selected.isSet(idx)) {
            self.focus = @intCast(row);
            self.anchor = self.focus;
            self.ensureVisible();
            break;
        }
    }
    const here = r.only_a + r.newer_a + r.size_differs;
    const there = r.only_b + r.newer_b + r.size_differs;
    if (here == 0 and there == 0) {
        self.setNotice("两栏一样：{d} 项名字、大小和修改时间都相同（用时 {d:.1} ms）", .{ r.same, ms }, false);
    } else {
        self.setNotice("已选中不同的项：这一栏 {d} 项（只在这边 {d}，较新 {d}），另一栏 {d} 项（只在那边 {d}，较新 {d}），大小不同 {d}；Shift+F5 可复制过去", .{ here, r.only_a, r.newer_a, there, r.only_b, r.newer_b, r.size_differs }, false);
    }
    self.invalidate();
}

fn shellTransfer(self: *App, fulls: []const []const u16, dst: []const u16, move: bool) !void {
    const op = try shell.IFileOperation.create();
    defer op.release();
    try op.setOwnerWindow(self.hwnd);
    try op.setOperationFlags(0x40); // FOF_ALLOWUNDO：进资源管理器的撤销记录
    var zb: [core.path.max_len + 1]u16 = undefined;
    if (dst.len >= zb.len) return error.NameTooLong;
    @memcpy(zb[0..dst.len], dst);
    zb[dst.len] = 0;
    const dest = try shell.IShellItem.fromPath(zb[0..dst.len :0].ptr);
    defer dest.release();
    for (fulls) |f| {
        if (f.len >= zb.len) continue;
        @memcpy(zb[0..f.len], f);
        zb[f.len] = 0;
        const item = try shell.IShellItem.fromPath(zb[0..f.len :0].ptr);
        defer item.release();
        if (move) try op.moveItem(item, dest) else try op.copyItem(item, dest);
    }
    try op.performOperations();
}

fn sameVolume(a: []const u16, b: []const u16) bool {
    // 超长路径（很少见）直接交给系统处理
    var za: [1024]u16 = undefined;
    var zb: [1024]u16 = undefined;
    if (a.len >= za.len or b.len >= zb.len) return false;
    @memcpy(za[0..a.len], a);
    za[a.len] = 0;
    @memcpy(zb[0..b.len], b);
    zb[b.len] = 0;
    // GetVolumePathNameW 认得挂载点（C:\mnt\d 可能是另一个卷）
    var va: [1024]u16 = undefined;
    var vb: [1024]u16 = undefined;
    if (!win32.GetVolumePathNameW(za[0..a.len :0], &va, va.len).toBool()) return false;
    if (!win32.GetVolumePathNameW(zb[0..b.len :0], &vb, vb.len).toBool()) return false;
    const la = std.mem.indexOfScalar(u16, &va, 0) orelse return false;
    const lb = std.mem.indexOfScalar(u16, &vb, 0) orelse return false;
    return eqlIgnoreCase(va[0..la], vb[0..lb]);
}

pub const CopyJob = struct {
    gpa: Allocator,
    hwnd: win32.HWND,
    src_dir: []u16 = &.{},
    dst_dir: []u16 = &.{},
    /// 已填好的名字（names_buf 的前缀；读剪贴板中途放弃时可能没填满）
    names: [][]u16 = &.{},
    names_buf: [][]u16 = &.{},
    /// 和 names 一一对应：在目标里的名字（开始前由 resolveDstNames 填，前 dst_count 个有效）
    dst_names: [][]u16 = &.{},
    dst_count: usize = 0,
    /// 在工作线程中核对历史用的身份；不让 UI 在复制结束后重新查整批文件。
    history_ids: []?undo_mod.Identity = &.{},
    /// 和 names_buf 一样长
    flags: []Flags = &.{},
    /// 目标里有几项同名（第一项是 names[first_conflict]），其中几项是文件夹对文件夹
    n_conflicts: u32 = 0,
    conflict_dirs: u32 = 0,
    first_conflict: usize = 0,
    /// 粘贴回来源文件夹（每项都起“- 副本”名字）
    same_folder: bool = false,
    /// 冲突时：替换 / 跳过（fastcopy 处理），保留两者（起新名字）
    exists: fastcopy.Exists = .fail,
    keep_both: bool = false,
    stats: fastcopy.Stats = .{},
    elapsed_ms: f64 = 0,
    err: ?fastcopy.Error = null,
    /// 剪切粘贴（同一个卷）：逐个 MoveFileExW，不复制数据
    move: bool = false,
    /// 只有剪贴板发起的移动才可能清除剪切状态。
    cut_clipboard_seq: ?u32 = null,
    /// 进度面板上的“取消”“暂停”
    cancel: std.atomic.Value(u32) = .init(0),
    pause: std.atomic.Value(u32) = .init(0),
    /// 后台统计出来的总量（统计完 `counted` 才置位）
    total_bytes: std.atomic.Value(u64) = .init(0),
    total_files: std.atomic.Value(u64) = .init(0),
    counted: std.atomic.Value(bool) = .init(false),
    /// 统计线程的取消（复制做完了统计还没完就不等了）
    count_stop: std.atomic.Value(u32) = .init(0),
    /// 开始时刻（qpc），界面线程用来算速度
    t0: i64 = 0,
    speed: f64 = 0,
    last_bytes: u64 = 0,
    last_t: i64 = 0,
    /// 速度曲线（和资源管理器“详细信息”里那张图一样，横轴是完成的百分比）：每 1% 一格，记那时的速度
    curve: [100]f32 = @splat(0),
    /// 进度卡片展开成带曲线的大卡片
    expanded: bool = false,

    /// both / skip：冲突对话框“让我决定每个文件”里这一项选了保留两者 / 跳过
    pub const Flags = packed struct(u8) { dir: bool = false, conflict: bool = false, renamed: bool = false, both: bool = false, skip: bool = false, _: u3 = 0 };

    fn nameStyle(j: *const CopyJob, i: usize) ?core.copyname.Style {
        if (j.same_folder) return .copy;
        const f = j.flags[i];
        return if (f.conflict and (j.keep_both or f.both)) .numbered else null;
    }

    fn replacesExisting(j: *const CopyJob, i: usize) bool {
        return j.exists == .overwrite and j.usesConflictPolicy(i);
    }

    fn usesConflictPolicy(j: *const CopyJob, i: usize) bool {
        const f = j.flags[i];
        return f.conflict and !f.renamed;
    }

    pub fn destroy(j: *CopyJob) void {
        for (j.names) |n| j.gpa.free(n);
        if (j.names_buf.len > 0) j.gpa.free(j.names_buf);
        for (j.dst_names[0..j.dst_count]) |n| j.gpa.free(n);
        if (j.dst_names.len > 0) j.gpa.free(j.dst_names);
        j.gpa.free(j.history_ids);
        if (j.flags.len > 0) j.gpa.free(j.flags);
        j.gpa.free(j.src_dir);
        j.gpa.free(j.dst_dir);
        j.gpa.destroy(j);
    }

    fn run(j: *CopyJob) void {
        const t0 = qpc();
        j.history_ids = j.gpa.alloc(?undo_mod.Identity, j.names.len) catch &.{};
        @memset(j.history_ids, null);
        // 复制时另开一个线程统计总量（进度条和剩余时间要用），不耽误复制本身
        const counter: ?std.Thread = if (j.move) null else std.Thread.spawn(.{ .stack_size = 128 * 1024 }, countAll, .{j}) catch null;
        if (j.move) j.moveAll() else j.copyAll() catch |e| {
            j.err = e;
        };
        if (!j.move and j.err == null and j.stats.failed.load(.monotonic) == 0 and j.cancel.load(.monotonic) == 0) {
            for (j.history_ids, 0..) |*id, i| {
                if (j.flags[i].conflict and !j.flags[i].renamed) continue;
                id.* = undo_mod.childIdentity(j.dst_dir, j.dst_names[i]);
            }
        }
        j.count_stop.store(1, .monotonic);
        if (counter) |t| t.join();
        var freq: i64 = 1;
        _ = ntdll.RtlQueryPerformanceFrequency(&freq);
        j.elapsed_ms = @as(f64, @floatFromInt(qpc() - t0)) * 1000 / @as(f64, @floatFromInt(freq));
        if (!win32.PostMessageW(j.hwnd, WM_COPY_DONE, 0, @bitCast(@intFromPtr(j))).toBool()) j.destroy();
    }

    fn copyBatch(j: *CopyJob, names: []const []const u16, dst_names: []const []const u16, exists: fastcopy.Exists) fastcopy.Error!void {
        if (names.len == 0 or j.cancel.load(.monotonic) != 0) return;
        try fastcopy.copyItemsAs(j.gpa, j.src_dir, j.dst_dir, names, dst_names, .{
            .exists = exists,
            .merge_existing_dirs = exists != .fail,
            .cancel = &j.cancel,
            .pause = &j.pause,
        }, &j.stats);
    }

    fn copyAll(j: *CopyJob) fastcopy.Error!void {
        if (j.exists == .fail) return j.copyBatch(@ptrCast(j.names), @ptrCast(j.dst_names), .fail);

        // 替换、跳过及合并只适用于已经确认的冲突。新名字在操作期间被占用时必须报错，
        // 而不是静默跳过后把占用它的项目登记成这次复制的副本。
        var n_old: usize = 0;
        for (0..j.names.len) |i| n_old += @intFromBool(j.usesConflictPolicy(i));
        if (n_old == 0 or n_old == j.names.len)
            return j.copyBatch(@ptrCast(j.names), @ptrCast(j.dst_names), if (n_old == 0) .fail else j.exists);
        const pairs = try j.gpa.alloc([]const u16, 2 * j.names.len);
        defer j.gpa.free(pairs);
        const names = pairs[0..j.names.len];
        const dst_names = pairs[j.names.len..];
        var old_at: usize = 0;
        var new_at = n_old;
        for (j.names, j.dst_names, 0..) |name, dst, i| {
            const at = if (j.usesConflictPolicy(i)) &old_at else &new_at;
            names[at.*] = name;
            dst_names[at.*] = dst;
            at.* += 1;
        }
        try j.copyBatch(names[0..n_old], dst_names[0..n_old], j.exists);
        try j.copyBatch(names[n_old..], dst_names[n_old..], .fail);
    }

    /// 统计要复制的总字节数和文件数：文件夹交给 foldersize（多线程 NtQueryDirectoryFile），顶层文件直接查大小。
    fn countAll(j: *CopyJob) void {
        var nb: [core.path.max_len + 8]u16 = undefined;
        const src_nt = core.path.toNt(&nb, j.src_dir) catch return;
        var dirs: std.ArrayList([]const u16) = .empty;
        defer dirs.deinit(j.gpa);
        var bytes: u64 = 0;
        var files: u64 = 0;
        var full: [core.path.max_len + 1]u16 = undefined;
        for (j.names, 0..) |name, i| {
            if (j.flags[i].dir) {
                dirs.append(j.gpa, name) catch return;
                continue;
            }
            const p = core.path.join(full[0..core.path.max_len], j.src_dir, name) catch continue;
            full[p.len] = 0;
            var d: win32.WIN32_FILE_ATTRIBUTE_DATA = undefined;
            if (win32.GetFileAttributesExW(full[0..p.len :0], win32.GetFileExInfoStandard, &d).toBool()) {
                bytes += (@as(u64, d.nFileSizeHigh) << 32) | d.nFileSizeLow;
                files += 1;
            }
        }
        if (dirs.items.len > 0) {
            const totals = j.gpa.alloc(foldersize.Total, dirs.items.len) catch return;
            defer j.gpa.free(totals);
            for (totals) |*t| t.* = .{};
            foldersize.run(j.gpa, src_nt, dirs.items, totals, .{ .current = &j.count_stop, .mine = 0 }, null, 2) catch return;
            if (j.count_stop.load(.monotonic) != 0) return;
            for (totals) |*t| {
                bytes += t.bytes.load(.monotonic);
                files += t.files.load(.monotonic);
            }
        }
        j.total_bytes.store(bytes, .monotonic);
        j.total_files.store(files, .monotonic);
        j.counted.store(true, .release);
    }

    /// 同一个卷里移动：MoveFileExW 不带 COPY_ALLOWED，只改目录项（实测对比见 bench.zig 第 6 节）。
    /// 冲突按选的做：替换（REPLACE_EXISTING，只读目标先去掉只读）、跳过、保留两者（目标名已经改好）。
    fn moveAll(j: *CopyJob) void {
        const a = j.gpa.alloc(u16, core.path.max_len + 1) catch return j.stats.fail(8);
        defer j.gpa.free(a);
        const b = j.gpa.alloc(u16, core.path.max_len + 1) catch return j.stats.fail(8);
        defer j.gpa.free(b);
        for (j.names, j.dst_names, 0..) |name, dst_name, i| {
            if (j.cancel.load(.monotonic) != 0) return;
            if (j.flags[i].conflict and j.exists == .skip) {
                _ = j.stats.skipped.fetchAdd(1, .monotonic);
                continue;
            }
            const pa = core.path.join(a[0..core.path.max_len], j.src_dir, name) catch {
                j.stats.fail(206); // ERROR_FILENAME_EXCED_RANGE
                continue;
            };
            a[pa.len] = 0;
            const pb = core.path.join(b[0..core.path.max_len], j.dst_dir, dst_name) catch {
                j.stats.fail(206);
                continue;
            };
            b[pb.len] = 0;
            const src_z = a[0..pa.len :0];
            const dst_z = b[0..pb.len :0];
            const replace = j.replacesExisting(i);
            const flags: u32 = if (replace) win32.MOVEFILE_REPLACE_EXISTING else 0;
            const id = if (i < j.history_ids.len and !j.flags[i].conflict) undo_mod.Identity.at(src_z) else null;
            var ok = win32.MoveFileExW(src_z, dst_z, flags).toBool();
            if (!ok and replace and std.os.windows.GetLastError() == .ACCESS_DENIED) {
                const da = win32.GetFileAttributesW(dst_z);
                const sticky: u32 = 0x1 | 0x2 | 0x4; // READONLY | HIDDEN | SYSTEM
                if (da != win32.INVALID_FILE_ATTRIBUTES and da & win32.FILE_ATTRIBUTE_DIRECTORY == 0 and da & sticky != 0 and
                    win32.SetFileAttributesW(dst_z, da & ~sticky).toBool())
                {
                    ok = win32.MoveFileExW(src_z, dst_z, flags).toBool();
                }
            }
            if (ok) {
                if (i < j.history_ids.len) j.history_ids[i] = id;
                _ = (if (j.flags[i].dir) &j.stats.dirs else &j.stats.files).fetchAdd(1, .monotonic);
            } else {
                j.stats.fail(@backingInt(std.os.windows.GetLastError()));
            }
        }
    }
};

fn onCopyDone(self: *App, job: *CopyJob) void {
    defer job.destroy();
    removeJob(CopyJob, &self.copy_jobs, job);
    if (self.del_jobs.items.len == 0 and self.copy_jobs.items.len == 0) _ = win32.KillTimer(self.hwnd, timer_progress);
    const files = job.stats.files.load(.monotonic) + job.stats.links.load(.monotonic);
    const dirs = job.stats.dirs.load(.monotonic);
    const failed = job.stats.failed.load(.monotonic);
    const skipped = job.stats.skipped.load(.monotonic);
    const canceled = job.cancel.load(.monotonic) != 0;
    const verb: []const u8 = if (job.move) i18n.t("移动") else i18n.t("复制");
    // 英文“已复制”要用过去式
    const done: []const u8 = if (job.move) i18n.pick("移动", "moved") else i18n.pick("复制", "copied");
    var skip_buf: [48]u8 = undefined;
    const skip_txt: []const u8 = if (skipped > 0) i18n.bufPrint(&skip_buf, "，跳过 {d} 个同名文件", .{skipped}) catch "" else "";
    if (job.err) |e| {
        self.setNotice("{s}失败：{t}", .{ verb, e }, true);
    } else if (canceled) {
        self.setNotice("已取消{s}：已{s} {d} 个文件、{d} 个文件夹", .{ verb, done, files, dirs }, false);
    } else if (failed > 0) {
        const code = job.stats.firstError() orelse 0;
        const name: []const u8 = if (std.enums.tagName(std.os.windows.Win32Error, @fromBackingInt(@intCast(@as(u16, @truncate(code)))))) |n| n else "?";
        self.setNotice("已{s} {d} 个文件、{d} 个文件夹{s}，用时 {d:.0} ms；{d} 个项目{s}失败（{s}）", .{ done, files, dirs, skip_txt, job.elapsed_ms, failed, done, name }, true);
    } else {
        self.setNotice("已{s} {d} 个文件、{d} 个文件夹{s}，用时 {d:.0} ms", .{ done, files, dirs, skip_txt, job.elapsed_ms }, false);
        if (!canceled) recordCopy(self, job);
        // 剪切的东西粘贴完就清空剪贴板（资源管理器的行为），避免再粘贴一次时找不到源文件
        if (job.cut_clipboard_seq) |seq| {
            if (win32.OpenClipboard(self.hwnd).toBool()) {
                defer _ = win32.CloseClipboard();
                if (win32.GetClipboardSequenceNumber() == seq) _ = win32.EmptyClipboard();
            }
        }
    }
    // 仍在同一个文件夹：刷新并选中刚粘贴的项目（和资源管理器一样）
    // 库里粘贴进的是默认保存位置：列表里的名字是完整路径
    const wd = self.writeDir() orelse &.{};
    const lib = libview.inLibrary(self) and wd.len == job.dst_dir.len and eqlIgnoreCase(wd, job.dst_dir);
    if (lib or eqlIgnoreCase(self.path.items, job.dst_dir)) {
        self.clearKeep();
        var fb: [core.path.max_len]u16 = undefined;
        for (job.dst_names[0..job.dst_count]) |n0| {
            const n = if (lib) (core.path.join(&fb, job.dst_dir, n0) catch continue) else n0;
            const d = self.gpa.dupe(u16, n) catch break;
            self.keep_selected.append(self.gpa, d) catch {
                self.gpa.free(d);
                break;
            };
        }
        self.select_after_load.clearRetainingCapacity();
        if (self.keep_selected.items.len > 0) self.select_after_load.appendSlice(self.gpa, self.keep_selected.items[0]) catch {};
        self.keep_scroll = self.scroll;
        self.reloadSilent();
    }
}

/// 记进撤销：只记新出现在目标里的项目。替换 / 跳过时和已有项目同名的那些不记，
/// 撤销时删掉它们会连同原来就在那里的内容一起删掉。
fn recordCopy(self: *App, job: *const CopyJob) void {
    const gpa = self.gpa;
    var keep: std.ArrayList([]const u16) = .empty;
    defer keep.deinit(gpa);
    var keep_ids: std.ArrayList(?undo_mod.Identity) = .empty;
    defer keep_ids.deinit(gpa);
    for (job.dst_names[0..job.dst_count], 0..) |n, i| {
        const f = job.flags[i];
        if (f.conflict and !f.renamed) continue;
        // 移动撤销是按同名搬回去：改过名的不记
        if (job.move and f.renamed) continue;
        keep.append(gpa, n) catch return;
        keep_ids.append(gpa, if (i < job.history_ids.len) job.history_ids[i] else null) catch return;
    }
    if (keep.items.len == 0) return;
    const names = undo_mod.dupeNames(gpa, keep.items) catch return;
    const dst = gpa.dupe(u16, job.dst_dir) catch {
        for (names) |n| gpa.free(n);
        gpa.free(names);
        return;
    };
    const ids = keep_ids.toOwnedSlice(gpa) catch {
        gpa.free(dst);
        for (names) |n| gpa.free(n);
        gpa.free(names);
        return;
    };
    if (job.move) {
        const src = gpa.dupe(u16, job.src_dir) catch {
            gpa.free(dst);
            gpa.free(ids);
            for (names) |n| gpa.free(n);
            gpa.free(names);
            return;
        };
        self.undo.push(gpa, .{ .move = .{ .src_dir = src, .dst_dir = dst, .names = names, .ids = ids } });
    } else {
        self.undo.push(gpa, .{ .copy = .{ .dst_dir = dst, .names = names, .ids = ids } });
    }
}

pub fn eqlIgnoreCase(a: []const u16, b: []const u16) bool {
    return a.len == b.len and startsWithIgnoreCase(a, b);
}

/// Shell 的 paste 动词：对“当前文件夹这个条目”执行，和资源管理器里在文件夹上右键粘贴是同一条路径。
fn shellPaste(self: *App) void {
    var buf: [core.path.max_len + 1]u16 = undefined;
    const dir = self.writeDir() orelse return;
    if (dir.len >= buf.len) return;
    @memcpy(buf[0..dir.len], dir);
    buf[dir.len] = 0;
    const p = buf[0..dir.len :0];
    var set: shell.ItemSet = .{};
    defer set.deinit(self.gpa);
    set.add(self.gpa, p) catch |e| return self.shellFailed(i18n.t("粘贴"), e);
    const cm = set.contextMenu(self.gpa, self.hwnd) catch |e| return self.shellFailed(i18n.t("粘贴"), e);
    defer cm.release();
    shell.invokeVerb(cm, self.hwnd, "paste", 0) catch |e| self.shellFailed(i18n.t("粘贴"), e);
}

/// SFTP 服务器上的右键菜单（Shell 的菜单对远程文件不适用）。
fn sftpMenu(self: *App, pt: win32.POINT, on_selection: bool) void {
    const m = win32.CreatePopupMenu() orelse return;
    defer _ = win32.DestroyMenu(m);
    const MF_STRING = 0;
    const MF_SEPARATOR = 0x800;
    const sel = on_selection and self.selected.count() > 0;
    if (sel) {
        _ = win32.AppendMenuW(m, MF_STRING, 1, i18n.T("打开(&O)"));
        _ = win32.AppendMenuW(m, MF_SEPARATOR, 0, null);
        _ = win32.AppendMenuW(m, MF_STRING, 2, i18n.T("复制(&C)"));
        _ = win32.AppendMenuW(m, MF_STRING, 6, i18n.T("复制地址(&A)"));
        _ = win32.AppendMenuW(m, MF_SEPARATOR, 0, null);
        _ = win32.AppendMenuW(m, MF_STRING, 4, i18n.T("删除(&D)"));
        if (self.selected.count() == 1) _ = win32.AppendMenuW(m, MF_STRING, 5, i18n.T("重命名(&M)"));
    } else {
        _ = win32.AppendMenuW(m, MF_STRING, 3, i18n.T("粘贴(&P)"));
        _ = win32.AppendMenuW(m, MF_STRING, 7, i18n.T("新建文件夹(&W)"));
        _ = win32.AppendMenuW(m, MF_SEPARATOR, 0, null);
        _ = win32.AppendMenuW(m, MF_STRING, 6, i18n.T("复制地址(&A)"));
        _ = win32.AppendMenuW(m, MF_STRING, 8, i18n.T("刷新(&E)"));
    }
    const id = win32.TrackPopupMenuEx(m, win32.TPM_RETURNCMD | win32.TPM_RIGHTBUTTON, pt.x, pt.y, self.hwnd, null);
    switch (id) {
        1 => self.openSelected() catch |e| self.report(e),
        2 => sftpview.copyOut(self),
        3 => sftpview.paste(self),
        4 => sftpview.delete(self),
        5 => self.beginRename(),
        6 => self.copyPath(),
        7 => sftpview.newFolder(self),
        8 => self.refresh() catch |e| self.report(e),
        else => {},
    }
}

/// 对选中项或文件夹空白处弹出对应的菜单；完整 Shell 扩展菜单按需加载。
fn showContextMenu(self: *App, pt: win32.POINT, on_selection: bool) void {
    self.endRename(true);
    if (binview.active(self)) return binview.contextMenu(self, pt, on_selection);
    if (recentview.active(self)) return recentview.contextMenu(self, pt, on_selection);
    if ((libview.active(self) or galleryview.active(self)) and libview.contextMenu(self, pt, on_selection)) return;
    if (!on_selection and (networkview.active(self) or netview.active(self))) return; // 网络 / UNC 服务器根不是普通文件夹
    if (!on_selection and devview.active(self)) return devview.backgroundMenu(self, pt);
    if (zipview.active(self)) return zipview.contextMenu(self, pt, on_selection);
    if (sftpview.active(self)) return self.sftpMenu(pt, on_selection);
    var buf: [core.path.max_len + 1]u16 = undefined;
    if (!on_selection) {
        const p = self.currentPathZ(&buf) orelse return;
        return bgmenu.show(self, pt, p);
    }
    if (self.selected.count() == 0) return;
    if (keyDown(win32.VK_SHIFT)) return self.showClassicItemMenu(pt);
    self.showQuickItemMenu(pt);
}

/// 精简右键菜单（Win11 资源管理器那种）：自己的固定项（打开、剪切、复制、重命名、删除、复制文件地址、属性），
/// 中间是系统菜单里 Win11 精简菜单也会显示的项和各软件加的命令（打开方式、以管理员身份运行、固定到“开始”、
/// 共享、压缩、编辑……，留哪些见 core.menufilter），最后是“显示更多选项”。
/// 系统菜单取不到（比如 Shell 扩展出错）时只显示固定项。
fn showQuickItemMenu(self: *App, pt: win32.POINT) void {
    const Item = enum(u32) {
        open = 0x8001,
        open_tab,
        cut,
        copy,
        rename,
        recycle,
        copy_path,
        properties,
        more,
    };
    const add = struct {
        fn item(menu: win32.HMENU, id: Item, label: [*:0]const u16, flags: u32) void {
            _ = win32.AppendMenuW(menu, flags, @backingInt(id), label);
        }
    }.item;
    const shell_first: u32 = 1;

    // 系统菜单：先取完整的，再删掉不要的，把自己的项插在前后
    var set: shell.ItemSet = .{};
    defer set.deinit(self.gpa);
    const cm: ?*shell.IContextMenu = blk: {
        self.collectSelection(&set) catch break :blk null;
        break :blk set.contextMenu(self.gpa, self.hwnd) catch null;
    };
    defer if (cm) |c| c.release();
    const menu = win32.CreatePopupMenu() orelse return;
    defer _ = win32.DestroyMenu(menu);
    if (cm) |c| {
        c.queryContextMenu(menu, shell_first, 0x7FFF, shell.CMF_NORMAL | shell.CMF_EXPLORE | shell.CMF_CANRENAME) catch {};
        pruneShellMenu(c, menu, shell_first);
    }

    const focus = self.focus;
    const single = self.selected.count() == 1;
    const can_open = single and focus != null and focus.? < self.list.rows() and self.selected.isSet(self.rowIdx(focus.?));
    var top: u32 = 0;
    const ins = struct {
        fn item(m: win32.HMENU, pos: *u32, flags: u32, id: usize, label: ?[*:0]const u16) void {
            _ = win32.InsertMenuW(m, pos.*, win32.MF_BYPOSITION | flags, id, label);
            pos.* += 1;
        }
    }.item;
    if (can_open) {
        ins(menu, &top, 0, @backingInt(Item.open), i18n.T("打开(&O)"));
        if (!self.flatView() and self.list.items.items(.attrs)[self.rowIdx(focus.?)].DIRECTORY)
            ins(menu, &top, 0, @backingInt(Item.open_tab), i18n.T("在新标签页中打开(&T)"));
        _ = win32.SetMenuDefaultItem(menu, @backingInt(Item.open), 0);
    }
    if (top > 0 and win32.GetMenuItemCount(menu) > @as(i32, @intCast(top))) ins(menu, &top, win32.MF_SEPARATOR, 0, null);
    if (win32.GetMenuItemCount(menu) > 0) _ = win32.AppendMenuW(menu, win32.MF_SEPARATOR, 0, null);

    const allow_edit = self.path.items.len != 0 and !netview.active(self) and !networkview.active(self);
    if (allow_edit) add(menu, .cut, i18n.T("剪切(&X)"), 0);
    add(menu, .copy, i18n.T("复制(&C)"), 0);
    if (allow_edit) {
        if (!self.flatView() or libview.inLibrary(self) or galleryview.active(self)) add(menu, .rename, i18n.T("重命名(&R)"), 0);
        add(menu, .recycle, i18n.T("删除(&D)"), 0);
    }
    _ = win32.AppendMenuW(menu, win32.MF_SEPARATOR, 0, null);
    add(menu, .copy_path, i18n.T("复制文件地址(&A)"), 0);
    add(menu, .properties, i18n.T("属性(&P)"), 0);
    _ = win32.AppendMenuW(menu, win32.MF_SEPARATOR, 0, null);
    add(menu, .more, i18n.T("显示更多选项(&S)"), 0);

    if (cm) |c| self.menu_handler = .init(c);
    defer if (cm != null) self.menu_handler.deinit();
    const cmd = win32.TrackPopupMenuEx(menu, win32.TPM_RETURNCMD | win32.TPM_RIGHTBUTTON, pt.x, pt.y, self.hwnd, null);
    if (cmd <= 0) return;
    const id: u32 = @intCast(cmd);
    if (id < 0x8000) {
        const c = cm orelse return;
        var vb: [64]u16 = undefined;
        if (c.verb(id - shell_first, &vb)) |v| {
            if (std.mem.eql(u16, v, L("rename"))) return self.beginRename();
            if (std.mem.eql(u16, v, L("delete")) and !keyDown(win32.VK_SHIFT)) return self.recycleSelection();
        }
        return self.invokeMenuId(c, id, shell_first, pt);
    }
    switch (std.enums.fromInt(Item, id) orelse return) {
        .open => self.openFocused(),
        .open_tab => {
            const row = self.focus orelse return;
            if (row < self.list.rows() and self.selected.isSet(self.rowIdx(row))) self.openRowInNewTab(row);
        },
        .cut => self.invokeOnSelection("cut"),
        .copy => self.invokeOnSelection("copy"),
        .rename => self.beginRename(),
        .recycle => if (keyDown(win32.VK_SHIFT)) self.deletePermanently() else self.recycleSelection(),
        .copy_path => self.copyPath(),
        .properties => self.invokeOnSelection("properties"),
        .more => self.showClassicItemMenu(pt),
    }
}

/// GetMenuState 的结果是不是分隔线：子菜单项的高字节是子菜单项数，不能直接看 MF_SEPARATOR 那一位。
fn isMenuSeparator(state: u32) bool {
    if (state == 0xFFFF_FFFF or state & win32.MF_POPUP != 0) return false;
    return state & win32.MF_SEPARATOR != 0;
}

/// 从系统的完整右键菜单里删掉精简菜单不显示的项（规则在 core.menufilter），再收拾多余的分隔线。
fn pruneShellMenu(cm: *shell.IContextMenu, menu: win32.HMENU, first: u32) void {
    var i: i32 = win32.GetMenuItemCount(menu) - 1;
    while (i >= 0) : (i -= 1) {
        const pos: u32 = @intCast(i);
        const state = win32.GetMenuState(menu, pos, win32.MF_BYPOSITION);
        if (state == 0xFFFF_FFFF or isMenuSeparator(state)) continue;
        var label_buf: [128]u16 = undefined;
        const n = win32.GetMenuStringW(menu, pos, &label_buf, label_buf.len, win32.MF_BYPOSITION);
        const label = label_buf[0..@intCast(@max(0, n))];
        var vb: [64]u16 = undefined;
        const id = win32.GetMenuItemID(menu, i);
        const verb: ?[]const u16 = if (state & win32.MF_POPUP == 0 and id != 0xFFFF_FFFF and id >= first) cm.verb(id - first, &vb) else null;
        if (!core.menufilter.keep(verb, label)) {
            _ = win32.DeleteMenu(menu, pos, win32.MF_BYPOSITION);
            continue;
        }
        var fixed: [128:0]u16 = @splat(0);
        if (core.menufilter.dropClashingAccel(label, fixed[0 .. fixed.len - 1])) |t| {
            fixed[t.len] = 0;
            const mii: win32.MENUITEMINFOW = .{ .fMask = win32.MIIM_STRING, .dwTypeData = &fixed };
            _ = win32.SetMenuItemInfoW(menu, pos, .TRUE, &mii);
        }
    }
    // 分隔线：开头、结尾、连着的都去掉
    var prev_sep = true;
    var j: i32 = 0;
    while (j < win32.GetMenuItemCount(menu)) {
        const pos: u32 = @intCast(j);
        const is_sep = isMenuSeparator(win32.GetMenuState(menu, pos, win32.MF_BYPOSITION));
        if (is_sep and prev_sep) {
            _ = win32.DeleteMenu(menu, pos, win32.MF_BYPOSITION);
            continue;
        }
        prev_sep = is_sep;
        j += 1;
    }
    const last = win32.GetMenuItemCount(menu) - 1;
    if (last >= 0 and isMenuSeparator(win32.GetMenuState(menu, @intCast(last), win32.MF_BYPOSITION)))
        _ = win32.DeleteMenu(menu, @intCast(last), win32.MF_BYPOSITION);
}

fn showClassicItemMenu(self: *App, pt: win32.POINT) void {
    var set: shell.ItemSet = .{};
    defer set.deinit(self.gpa);
    self.collectSelection(&set) catch |e| return self.shellFailed(i18n.t("右键菜单"), e);
    const cm = set.contextMenu(self.gpa, self.hwnd) catch |e| return self.shellFailed(i18n.t("右键菜单"), e);
    defer cm.release();

    const menu = win32.CreatePopupMenu() orelse return;
    defer _ = win32.DestroyMenu(menu);
    const first: u32 = 1;
    var flags: u32 = shell.CMF_NORMAL | shell.CMF_EXPLORE | shell.CMF_CANRENAME;
    if (keyDown(win32.VK_SHIFT)) flags |= shell.CMF_EXTENDEDVERBS;
    cm.queryContextMenu(menu, first, 0x7FFF, flags) catch |e| return self.shellFailed(i18n.t("右键菜单"), e);

    self.menu_handler = .init(cm);
    defer self.menu_handler.deinit();
    const cmd = win32.TrackPopupMenuEx(menu, win32.TPM_RETURNCMD | win32.TPM_RIGHTBUTTON, pt.x, pt.y, self.hwnd, null);
    if (cmd <= 0) return;
    const id: u32 = @intCast(cmd);
    var vb: [64]u16 = undefined;
    if (cm.verb(id - first, &vb)) |v| {
        // “重命名”自己做（原地编辑框），Shell 的重命名需要它自己的视图窗口
        if (std.mem.eql(u16, v, L("rename"))) return self.beginRename();
        // “删除”走和 Delete 键一样的路径，才能 Ctrl+Z 还原（按住 Shift 点的是永久删除，交给 Shell）
        if (std.mem.eql(u16, v, L("delete")) and !keyDown(win32.VK_SHIFT)) return self.recycleSelection();
    }
    self.invokeMenuId(cm, id, first, pt);
}

/// 空白处菜单里 Shell 给的那部分命令（bgmenu.zig 弹出菜单后调）。
pub fn runBackgroundCommand(self: *App, cm: *shell.IContextMenu, id: u32, first: u32, pt: win32.POINT) void {
    var vb: [64]u16 = undefined;
    if (cm.verb(id - first, &vb)) |v| {
        // “粘贴”走和 Ctrl+V 一样的路径（能自己并行复制时就不交给 Shell）
        if (std.mem.eql(u16, v, L("paste"))) return self.pasteHere();
    }
    self.invokeMenuId(cm, id, first, pt);
}

fn invokeMenuId(self: *App, cm: *shell.IContextMenu, id: u32, first: u32, pt: win32.POINT) void {
    var mods: u32 = 0;
    if (keyDown(win32.VK_SHIFT)) mods |= shell.CMIC_MASK_SHIFT_DOWN;
    if (keyDown(win32.VK_CONTROL)) mods |= shell.CMIC_MASK_CONTROL_DOWN;
    shell.invokeId(cm, self.hwnd, id, first, pt, mods) catch |e| self.shellFailed(i18n.t("菜单命令"), e);
    quickpins.refresh(self, true); // 可能是“固定到快速访问”
}

/// WM_CONTEXTMENU：鼠标右键（屏幕坐标）或键盘（Shift+F10 / 菜单键，坐标为 -1）。
fn onContextMenu(self: *App, lp: win32.LPARAM) void {
    if (lp == -1) {
        // 键盘：菜单出现在焦点行下面
        var pt: win32.POINT = .{ .x = @intFromFloat(pad + icon_slot), .y = @intFromFloat(self.listTop() + row_h) };
        if (self.focus) |row| {
            const y = if (self.view == .details) self.listTop() + self.rowTop(row) + row_h - self.scroll else grid.nameRect(self, row).bottom;
            pt.y = @intFromFloat(std.math.clamp(y, self.listTop(), self.listTop() + self.listHeight()));
            if (self.view != .details) pt.x = @intFromFloat(grid.nameRect(self, row).left);
        }
        pt.x = @intFromFloat(@as(f32, @floatFromInt(pt.x)) * self.dpi / 96);
        pt.y = @intFromFloat(@as(f32, @floatFromInt(pt.y)) * self.dpi / 96);
        _ = win32.ClientToScreen(self.hwnd, &pt);
        return self.showContextMenu(pt, self.selected.count() > 0);
    }
    const pt: win32.POINT = .{ .x = win32.xParam(lp), .y = win32.yParam(lp) };
    var client = pt;
    var origin: win32.POINT = .{ .x = 0, .y = 0 };
    _ = win32.ClientToScreen(self.hwnd, &origin);
    client.x -= origin.x;
    client.y -= origin.y;
    switch (self.hitTest(self.toDip(client.x), self.toDip(client.y))) {
        .row => self.showContextMenu(pt, true),
        .list_blank => self.showContextMenu(pt, false),
        .tab, .tab_close => |i| tabs_mod.contextMenu(self, i, pt),
        .header, .header_split, .header_drop => if (self.view == .details) columns_mod.headerMenu(self, pt),
        // 后退 / 前进上点右键：最近的位置
        .button => |b| if (b == .back or b == .forward) history.menu(self, pt),
        else => {},
    }
}

// ---- 永久删除（Shift+Delete）

const DeleteJob = struct {
    gpa: Allocator,
    hwnd: win32.HWND,
    container_nt: []u16,
    names: [][]u16,
    stats: fastdelete.Stats = .{},
    elapsed_ms: f64 = 0,
    err: ?fastdelete.Error = null,

    fn destroy(j: *DeleteJob) void {
        for (j.names) |n| j.gpa.free(n);
        j.gpa.free(j.names);
        j.gpa.free(j.container_nt);
        j.gpa.destroy(j);
    }

    fn run(j: *DeleteJob) void {
        const t0 = qpc();
        fastdelete.deleteItems(j.gpa, j.container_nt, j.names, .{}, &j.stats) catch |e| {
            j.err = e;
        };
        var freq: i64 = 1;
        _ = ntdll.RtlQueryPerformanceFrequency(&freq);
        j.elapsed_ms = @as(f64, @floatFromInt(qpc() - t0)) * 1000 / @as(f64, @floatFromInt(freq));
        if (!win32.PostMessageW(j.hwnd, WM_DELETE_DONE, 0, @bitCast(@intFromPtr(j))).toBool()) j.destroy();
    }
};

fn deletePermanently(self: *App) void {
    if (drivesview.active(self) or netview.active(self)) return;
    // 设备上没有回收站：Delete 和 Shift+Delete 都交给 Shell 的删除（它自己确认）
    if (devview.active(self)) return self.invokeOnSelection("delete");
    if (sftpview.active(self)) return sftpview.delete(self);
    if (binview.active(self)) return binview.deleteSelection(self);
    if (recentview.active(self)) return recentview.forgetSelection(self);
    if (zipview.active(self)) return zipview.readOnly(self);
    if (networkview.active(self)) return;
    if (libview.active(self) and !libview.inLibrary(self)) return;
    if (self.fullNames() and !libview.sameParent(self)) return self.setNotice("选中的项目在不同的文件夹里，永久删除一次只能对同一个文件夹里的项目做", .{}, true);
    const count = self.selected.count();
    if (count == 0) return;
    self.endRename(false);

    // 确认框（和资源管理器一样，永久删除前必须确认）
    if (!confirmdlg.askDelete(self, count, true)) return;

    const job = self.makeDeleteJob(count) catch |e| return self.report(e);
    _ = self.nextAfterDelete(&self.after_delete);
    const t = std.Thread.spawn(.{ .stack_size = 256 * 1024 }, DeleteJob.run, .{job}) catch {
        job.destroy();
        return self.setNotice("无法启动删除线程", .{}, true);
    };
    t.detach();
    self.del_jobs.append(self.gpa, job) catch {};
    _ = win32.SetTimer(self.hwnd, timer_progress, 100, null);
    self.invalidate();
}

fn removeJob(comptime T: type, list: *std.ArrayList(*T), job: *T) void {
    for (list.items, 0..) |j, i| if (j == job) {
        _ = list.swapRemove(i);
        return;
    };
}

fn makeDeleteJob(self: *App, count: usize) !*DeleteJob {
    const job = try self.gpa.create(DeleteJob);
    errdefer self.gpa.destroy(job);
    var nt_buf: [core.path.max_len + 8]u16 = undefined;
    // 库里：选中项都在同一个文件夹（调用方查过），容器是那个文件夹，名字去掉文件夹部分
    var lib_dir: []const u16 = &.{};
    if (self.fullNames()) {
        var it0 = self.selected.iterator(.{});
        const first = self.list.name(@intCast(it0.next() orelse return error.NothingSelected));
        lib_dir = first[0 .. std.mem.lastIndexOfScalar(u16, first, '\\') orelse return error.NameTooLong];
        if (lib_dir.len == 2) lib_dir = first[0..3]; // “C:\x” 的父文件夹是 “C:\”
    }
    const container = try self.gpa.dupe(u16, core.path.toNt(&nt_buf, if (lib_dir.len > 0) lib_dir else self.path.items) catch return error.NameTooLong);
    errdefer self.gpa.free(container);
    const names = try self.gpa.alloc([]u16, count);
    var filled: usize = 0;
    errdefer {
        for (names[0..filled]) |n| self.gpa.free(n);
        self.gpa.free(names);
    }
    var it = self.selected.iterator(.{});
    while (it.next()) |idx| : (filled += 1) {
        const n = self.list.name(@intCast(idx));
        names[filled] = try self.gpa.dupe(u16, if (lib_dir.len > 0) n[(std.mem.lastIndexOfScalar(u16, n, '\\') orelse 0) + 1 ..] else n);
    }
    job.* = .{ .gpa = self.gpa, .hwnd = self.hwnd, .container_nt = container, .names = names[0..filled] };
    return job;
}

fn onDeleteDone(self: *App, job: *DeleteJob) void {
    defer job.destroy();
    removeJob(DeleteJob, &self.del_jobs, job);
    if (self.del_jobs.items.len == 0 and self.copy_jobs.items.len == 0) _ = win32.KillTimer(self.hwnd, timer_progress);
    const files = job.stats.files.load(.monotonic);
    const dirs = job.stats.dirs.load(.monotonic);
    const failed = job.stats.failed.load(.monotonic);
    if (job.err) |e| {
        self.setNotice("永久删除失败：{t}", .{e}, true);
    } else if (failed > 0) {
        self.setNotice("已永久删除 {d} 个文件、{d} 个文件夹，用时 {d:.0} ms；{d} 个项目删除失败（{?t}，可能被占用或没有权限）", .{ files, dirs, job.elapsed_ms, failed, job.stats.firstError() }, true);
    } else {
        self.setNotice("已永久删除 {d} 个文件、{d} 个文件夹，用时 {d:.0} ms", .{ files, dirs, job.elapsed_ms }, false);
    }
    // 搜索结果：只拿掉删掉的那几行（job.names 就是它们在列表里的名字）；
    // 普通文件夹：重扫，滚动位置不动，焦点落在被删项后面那一项
    if (self.search.active and (!self.fullNames() or self.search.global)) {
        self.after_delete.clearRetainingCapacity();
        return self.pruneDeleted(@ptrCast(job.names));
    }
    if (self.path.items.len == 0) return;
    const next: ?[]const u16 = if (self.after_delete.items.len > 0) self.after_delete.items else null;
    self.keepAfterDelete(next);
    self.reloadSilent();
    self.after_delete.clearRetainingCapacity();
}

// ---- 新建文件夹（Ctrl+Shift+N）

pub fn newFolder(self: *App) void {
    if (zipview.active(self)) return zipview.readOnly(self);
    if (devview.active(self)) return devview.newFolder(self);
    if (sftpview.active(self)) return sftpview.newFolder(self);
    const dir = self.writeDir() orelse {
        if (libview.inLibrary(self)) self.setNotice("这个库还没有默认保存位置：先在“管理库”里添加一个文件夹", .{}, true);
        if (libview.active(self) and !libview.inLibrary(self)) libview.newLibrary(self);
        return;
    };
    self.endRename(true);
    var buf: [core.path.max_len + 1]u16 = undefined;
    var name_buf: [64]u16 = undefined;
    const base = i18n.T("新建文件夹");
    var n: u32 = 1;
    while (n < 1000) : (n += 1) {
        var name: []const u16 = base;
        if (n > 1) {
            var tmp: [16]u8 = undefined;
            const suffix = std.fmt.bufPrint(&tmp, " ({d})", .{n}) catch unreachable;
            @memcpy(name_buf[0..base.len], base);
            for (suffix, 0..) |c, i| name_buf[base.len + i] = c;
            name = name_buf[0 .. base.len + suffix.len];
        }
        const full = core.path.join(buf[0..core.path.max_len], dir, name) catch return;
        buf[full.len] = 0;
        if (win32.CreateDirectoryW(buf[0..full.len :0], null).toBool()) {
            if (self.gpa.dupe(u16, dir)) |d| {
                if (self.gpa.dupe(u16, name)) |nm| {
                    self.undo.push(self.gpa, .{ .new_folder = .{ .dir = d, .name = nm } });
                } else |_| self.gpa.free(d);
            } else |_| {}
            self.keepNew(dir, name, true);
            self.reloadSilent();
            return;
        }
        const err = std.os.windows.GetLastError();
        if (err != .ALREADY_EXISTS) return self.setNotice("新建文件夹失败（{t}）", .{err}, true);
    }
}

// ---- 原地重命名（F2）

fn beginRename(self: *App) void {
    // 库里面（完整路径）和“库”这一层（改的是库的名字）可以重命名；其余平铺视图不行
    const lib_ok = (libview.active(self) and (libview.inLibrary(self) or self.libs.items.len > 0)) or galleryview.active(self);
    if (drivesview.active(self) or self.edit != null or (self.flatView() and !lib_ok) or netview.active(self)) return;
    if (zipview.active(self)) return zipview.readOnly(self);
    const row = self.focus orelse return;
    const idx = self.rowIdx(row);
    const full = self.list.name(idx);
    const name = self.list.baseName(idx);
    self.clearBatch();
    // 选中了多项、焦点在其中：批量重命名（资源管理器的做法：都改成“新名字 (n)”，各自保留扩展名）
    if (self.selected.count() > 1 and self.selected.isSet(idx) and !libview.active(self)) {
        var it = self.selected.iterator(.{});
        while (it.next()) |i| {
            if (i == idx) continue;
            const d = self.gpa.dupe(u16, self.list.name(@intCast(i))) catch break;
            self.rename_batch.append(self.gpa, d) catch {
                self.gpa.free(d);
                break;
            };
        }
    } else self.selectOnly(row);
    self.ensureVisible();
    self.invalidate();

    // edit_name 存完整的名字（搜索结果里带文件夹部分），编辑框里只显示最后一段
    self.edit_name.clearRetainingCapacity();
    self.edit_name.appendSlice(self.gpa, full) catch return;
    const y = self.listTop() + self.rowTop(row) - self.scroll;
    const r: d2d.RectF = if (self.view != .details) grid.nameRect(self, row) else .{ .left = self.listLeft() + self.lead() - 6, .top = y + 2, .right = self.nameRight() - 8, .bottom = y + row_h - 2 };
    const edit = self.createEdit(name, r, 255, true) orelse return;
    self.edit_kind = .rename;
    // 文件默认只选中主名，不选扩展名（资源管理器的习惯）
    const is_dir = self.list.items.items(.attrs)[idx].DIRECTORY;
    const stem_end: usize = if (!is_dir) (if (std.mem.lastIndexOfScalar(u16, name, '.')) |d| (if (d > 0) d else name.len) else name.len) else name.len;
    _ = win32.SendMessageW(edit, win32.EM_SETSEL, 0, @intCast(stem_end));
}

/// 在 `r`（DIP）处放一个系统 EDIT 控件（输入法、剪贴板、撤销都由系统提供），获得焦点。
pub fn createEdit(self: *App, text: []const u16, r: d2d.RectF, limit: usize, border: bool) ?win32.HWND {
    const z = self.gpa.allocSentinel(u16, text.len, 0) catch return null;
    defer self.gpa.free(z);
    @memcpy(z[0..text.len], text);
    const k = self.dpi / 96;
    const hinst: win32.HINSTANCE = @ptrCast(win32.GetModuleHandleW(null).?);
    const edit = win32.CreateWindowExW(
        0,
        L("EDIT"),
        z,
        win32.WS_CHILD | win32.WS_VISIBLE | win32.ES_AUTOHSCROLL | @as(u32, if (border) win32.WS_BORDER else 0),
        @intFromFloat(r.left * k),
        @intFromFloat(r.top * k),
        @intFromFloat((r.right - r.left) * k),
        @intFromFloat((r.bottom - r.top) * k),
        self.hwnd,
        null,
        hinst,
        null,
    ) orelse return null;
    // 字号和界面一致（12 DIP），按当前 DPI 换算成像素
    if (self.edit_font) |f| _ = win32.DeleteObject(f);
    self.edit_font = win32.CreateFontW(-@as(i32, @intFromFloat(@round(12 * k))), 0, 0, 0, win32.FW_NORMAL, 0, 0, 0, win32.DEFAULT_CHARSET, 0, 0, win32.CLEARTYPE_QUALITY, 0, L("Segoe UI"));
    if (self.edit_font) |f| _ = win32.SendMessageW(edit, win32.WM_SETFONT, @intFromPtr(f), 1);
    _ = win32.SendMessageW(edit, win32.EM_LIMITTEXT, limit, 0);
    _ = win32.SetWindowLongPtrW(edit, win32.GWLP_USERDATA, @bitCast(@intFromPtr(self)));
    self.edit_old_proc = win32.SetWindowLongPtrW(edit, win32.GWLP_WNDPROC, @bitCast(@intFromPtr(&editProc)));
    self.edit = edit;
    _ = win32.SetFocus(edit);
    return edit;
}

/// 编辑框怎么结束的（WM_RENAME_END 的 wParam）。
const EditEnd = enum(usize) { cancel = 0, leave = 1, enter = 2 };

fn editProc(hwnd: win32.HWND, msg: u32, wp: win32.WPARAM, lp: win32.LPARAM) callconv(.winapi) win32.LRESULT {
    const self: *App = @ptrFromInt(@as(usize, @bitCast(win32.GetWindowLongPtrW(hwnd, win32.GWLP_USERDATA))));
    switch (msg) {
        win32.WM_GETDLGCODE => return win32.DLGC_WANTALLKEYS,
        win32.WM_KEYDOWN => switch (wp) {
            win32.VK_RETURN => {
                if (self.edit_kind == .search) searchsuggest.pickSelected(self);
                _ = win32.PostMessageW(self.hwnd, WM_RENAME_END, @backingInt(EditEnd.enter), @bitCast(@intFromPtr(hwnd)));
                return 0;
            },
            win32.VK_ESCAPE => {
                _ = win32.PostMessageW(self.hwnd, WM_RENAME_END, @backingInt(EditEnd.cancel), @bitCast(@intFromPtr(hwnd)));
                return 0;
            },
            win32.VK_UP, win32.VK_DOWN => if (self.edit_kind == .search) {
                if (searchsuggest.move(self, if (wp == win32.VK_UP) -1 else 1)) return 0;
            } else if (self.edit_kind == .palette) {
                palette_mod.move(self, if (wp == win32.VK_UP) -1 else 1);
                return 0;
            },
            win32.VK_DELETE => if (self.edit_kind == .search and searchsuggest.deleteSelected(self)) return 0,
            win32.VK_PRIOR, win32.VK_NEXT => if (self.edit_kind == .palette) {
                palette_mod.move(self, switch (wp) {
                    win32.VK_UP => -1,
                    win32.VK_DOWN => 1,
                    win32.VK_PRIOR => -8,
                    else => 8,
                });
                return 0;
            },
            else => {},
        },
        win32.WM_CHAR => if (wp == '\r' or wp == 0x1B) return 0, // 不要“叮”一声
        win32.WM_KILLFOCUS => _ = win32.PostMessageW(self.hwnd, WM_RENAME_END, @backingInt(EditEnd.leave), @bitCast(@intFromPtr(hwnd))),
        else => {},
    }
    const old: win32.WNDPROC = @ptrFromInt(@as(usize, @bitCast(self.edit_old_proc)));
    return win32.CallWindowProcW(old, hwnd, msg, wp, lp);
}

/// 结束编辑。`commit` 为 true 表示“点到外面”：重命名会提交（资源管理器的行为），地址输入则放弃。
pub fn endRename(self: *App, commit: bool) void {
    self.endEdit(if (commit) .leave else .cancel);
}

fn endEdit(self: *App, how: EditEnd) void {
    const edit = self.edit orelse return;
    self.edit = null;
    const n: usize = @intCast(@max(0, win32.GetWindowTextLengthW(edit)));
    const buf = self.gpa.alloc(u16, n + 1) catch {
        _ = win32.DestroyWindow(edit);
        return;
    };
    defer self.gpa.free(buf);
    const got: usize = @intCast(@max(0, win32.GetWindowTextW(edit, buf.ptr, @intCast(buf.len))));
    // 只有焦点还在编辑框上时才拿回来；因为切到别的程序而结束编辑时不抢焦点
    const had_focus = win32.GetFocus() == edit;
    _ = win32.DestroyWindow(edit);
    if (had_focus) _ = win32.SetFocus(self.hwnd);
    switch (self.edit_kind) {
        .rename => {
            if (how != .cancel) {
                if (self.rename_batch.items.len > 0) self.doBatchRename(buf[0..got]) else self.doRename(self.edit_name.items, buf[0..got]);
            }
            self.clearBatch();
        },
        .address => if (how == .enter) addressbar.commit(self, buf[0..got]),
        .search => searchbox.onEditEnd(self, buf[0..got], how == .cancel),
        .palette => palette_mod.onEditEnd(self, how == .enter),
        .prop => if (how != .cancel) detailspane.onEditEnd(self, buf[0..got]) else {
            self.prop_editing = null;
        },
    }
    self.invalidate();
}

fn doRename(self: *App, old: []const u16, new_raw: []const u16) void {
    // 和资源管理器一样去掉首尾空格；Win32 也会去掉末尾的点
    var new = std.mem.trim(u16, new_raw, &.{' '});
    while (new.len > 0 and new[new.len - 1] == '.') new = new[0 .. new.len - 1];
    if (new.len == 0 or std.mem.eql(u16, new, old)) return;
    if (std.mem.indexOfAny(u16, new, L("\\/:*?\"<>|")) != null) {
        return self.setNotice("文件名不能包含下列任何字符：\\ / : * ? \" < > |", .{}, true);
    }
    if (libview.active(self) and !libview.inLibrary(self)) return libview.renameLibrary(self, old, new);
    if (devview.active(self)) return devview.rename(self, old, new);
    if (sftpview.active(self)) return sftpview.rename(self, old, new);
    var a: [core.path.max_len + 1]u16 = undefined;
    var b: [core.path.max_len + 1]u16 = undefined;
    // 库里的名字本身就是完整路径
    const pa = if (self.fullNames()) blk: {
        if (old.len > core.path.max_len) return;
        @memcpy(a[0..old.len], old);
        break :blk a[0..old.len];
    } else core.path.join(a[0..core.path.max_len], self.path.items, old) catch return;
    a[pa.len] = 0;
    // 搜索结果里 old 是相对路径：新名字放回同一个文件夹
    const pb = core.path.join(b[0..core.path.max_len], pa[0 .. (std.mem.lastIndexOfScalar(u16, pa, '\\') orelse pa.len) + 1], new) catch return;
    b[pb.len] = 0;
    // MoveFileExW 不带 REPLACE_EXISTING：目标已存在时失败，不会覆盖
    const identity = undo_mod.Identity.at(pa);
    if (!win32.MoveFileExW(a[0..pa.len :0], b[0..pb.len :0], 0).toBool()) {
        const err = std.os.windows.GetLastError();
        return self.setNotice("重命名失败（{t}）", .{err}, true);
    }
    recordRename(self, pa, pb, identity);
    self.keepOnly(if (self.fullNames()) pb else new, false);
    self.reloadSilent();
}

fn isDirAt(buf: *[core.path.max_len + 1]u16, dir: []const u16, name: []const u16) bool {
    const p = core.path.join(buf[0..core.path.max_len], dir, name) catch return false;
    buf[p.len] = 0;
    const attrs = win32.GetFileAttributesW(buf[0..p.len :0]);
    return attrs != win32.INVALID_FILE_ATTRIBUTES and attrs & win32.FILE_ATTRIBUTE_DIRECTORY != 0;
}

// ---- 拖放（dragdrop.zig）

fn startDragOut(self: *App, right: bool) void {
    if (self.selected.count() == 0) return;
    var set: shell.ItemSet = .{};
    defer set.deinit(self.gpa);
    self.collectSelection(&set) catch return;
    self.dragging_out = true;
    defer self.dragging_out = false;
    const effect = dragdrop.dragOut(self.gpa, self.hwnd, &set, right);
    // 移到了别处：文件夹监视会刷新；这里立刻刷一次更快
    if (effect & dragdrop.DROPEFFECT_MOVE != 0) {
        if (self.search.active) searchbox.rerun(self) else self.reloadSilent();
    }
}

/// 拖动经过窗口时：悬停在文件夹（行）上就放进它，悬停在列表其他地方就放进当前文件夹。
fn resolveDrop(ctx: *anyopaque, pt: win32.POINT, buf: []u16) ?[:0]const u16 {
    const self: *App = @ptrCast(@alignCast(ctx));
    var client = pt;
    _ = win32.ScreenToClient(self.hwnd, &client);
    const hit = self.hitTest(self.toDip(client.x), self.toDip(client.y));
    var highlight: Hit = .none;
    defer if (!std.meta.eql(highlight, self.drop_hit)) {
        self.drop_hit = highlight;
        self.invalidate();
    };
    switch (hit) {
        .row => |row| {
            if (self.flatView()) return null;
            const idx = self.rowIdx(row);
            const is_dir = self.list.items.items(.attrs)[idx].DIRECTORY;
            if (is_dir and !(self.dragging_out and self.selected.isSet(idx))) {
                const p = (if (devview.active(self)) devview.dropTarget(self, idx, buf) else self.fullPathZ(@ptrCast(buf.ptr), idx)) orelse return null;
                highlight = hit;
                return p;
            }
        },
        .list_blank => if (self.writeDir() == null and !devview.active(self)) return null,
        // 导航窗格：放到文件夹 / 驱动器上，放到“回收站”上就是删除到回收站（交给回收站自己的放置目标）
        .nav_row => |i| {
            const n = self.nav.nodes.items[i];
            const p: []const u16 = switch (n.kind) {
                .cloud, .known, .pinned, .drive, .folder, .distro, .profile => n.path,
                .recent, .gallery, .libraries, .library, .network, .linux => return null,
                .bin => L("::{645FF040-5081-101B-9F08-00AA002F954E}"),
                // 手机：放到它的 Shell 放置目标上（复制到设备，和资源管理器一样）
                .device => if (n.shell_id.len > 0) n.shell_id else return null,
                .separator, .computer, .control => return null,
            };
            if (p.len >= buf.len) return null;
            @memcpy(buf[0..p.len], p);
            buf[p.len] = 0;
            highlight = hit;
            return buf[0..p.len :0];
        },
        // 标签页：放进那个标签页的文件夹
        .tab => |i| {
            const p = tabs_mod.pathOf(self, i);
            if (p.len == 0 or p.len >= buf.len or isVirtualPath(p)) return null;
            @memcpy(buf[0..p.len], p);
            buf[p.len] = 0;
            highlight = hit;
            return buf[0..p.len :0];
        },
        else => return null,
    }
    // 放进当前文件夹：自己拖出来的又放回原处不算；搜索结果来自很多文件夹，空白处不接收
    if (self.dragging_out or self.search.active) return null;
    if (devview.active(self)) return devview.dropTarget(self, null, buf);
    const dir = self.writeDir() orelse return null;
    if (dir.len >= buf.len) return null;
    @memcpy(buf[0..dir.len], dir);
    buf[dir.len] = 0;
    return buf[0..dir.len :0];
}

fn dropDone(ctx: *anyopaque, dropped: bool) void {
    const self: *App = @ptrCast(@alignCast(ctx));
    self.drop_hit = .none;
    self.invalidate();
    if (dropped and !self.search.active) self.reloadSilent();
}

fn clearBatch(self: *App) void {
    for (self.rename_batch.items) |n| self.gpa.free(n);
    self.rename_batch.clearRetainingCapacity();
}

fn extOf(name: []const u16, is_dir: bool) []const u16 {
    if (is_dir) return name[name.len..];
    const d = std.mem.lastIndexOfScalar(u16, name, '.') orelse return name[name.len..];
    return if (d == 0) name[name.len..] else name[d..];
}

/// 批量重命名：正在编辑的那项是“新名字 (1)”，其他选中项按列表顺序 (2)、(3)……；每项保留自己的扩展名。
/// 目标名字已经存在的那项跳过。整批记一条撤销。
fn doBatchRename(self: *App, new_raw: []const u16) void {
    const gpa = self.gpa;
    var base = std.mem.trim(u16, new_raw, &.{' '});
    while (base.len > 0 and base[base.len - 1] == '.') base = base[0 .. base.len - 1];
    if (base.len == 0) return;
    if (std.mem.indexOfAny(u16, base, L("\\/:*?\"<>|")) != null) {
        return self.setNotice("文件名不能包含下列任何字符：\\ / : * ? \" < > |", .{}, true);
    }
    // 打的名字带着正在编辑那项的扩展名：去掉（每项用自己的）
    const first_name = self.edit_name.items;
    const first_leaf = first_name[(if (std.mem.lastIndexOfScalar(u16, first_name, '\\')) |i| i + 1 else 0)..];
    var a: [core.path.max_len + 1]u16 = undefined;
    var b: [core.path.max_len + 1]u16 = undefined;
    const first_is_dir = isDirAt(&a, self.path.items, first_name);
    const first_ext = extOf(first_leaf, first_is_dir);
    if (first_ext.len > 0 and base.len > first_ext.len and eqlIgnoreCase(base[base.len - first_ext.len ..], first_ext)) base = base[0 .. base.len - first_ext.len];

    var from: std.ArrayList([]u16) = .empty;
    var to: std.ArrayList([]u16) = .empty;
    var ids: std.ArrayList(?undo_mod.Identity) = .empty;
    defer {
        for (from.items) |x| gpa.free(x);
        for (to.items) |x| gpa.free(x);
        from.deinit(gpa);
        to.deinit(gpa);
        ids.deinit(gpa);
    }
    var nb: [300]u16 = undefined;
    var k: usize = 0;
    var failed: usize = 0;
    var first_new: []const u16 = &.{};
    const all = gpa.alloc([]const u16, self.rename_batch.items.len + 1) catch return;
    defer gpa.free(all);
    all[0] = first_name;
    for (self.rename_batch.items, all[1..]) |n, *d| d.* = n;
    for (all) |name| {
        k += 1;
        const leaf_start = (if (std.mem.lastIndexOfScalar(u16, name, '\\')) |i| i + 1 else 0);
        const is_dir = isDirAt(&a, self.path.items, name);
        const ext = extOf(name[leaf_start..], is_dir);
        var tmp: [24]u8 = undefined;
        const suffix = std.fmt.bufPrint(&tmp, " ({d})", .{k}) catch unreachable;
        if (base.len + suffix.len + ext.len > nb.len) {
            failed += 1;
            continue;
        }
        @memcpy(nb[0..base.len], base);
        for (suffix, 0..) |c, i| nb[base.len + i] = c;
        @memcpy(nb[base.len + suffix.len ..][0..ext.len], ext);
        const new_leaf = nb[0 .. base.len + suffix.len + ext.len];
        const pa = core.path.join(a[0..core.path.max_len], self.path.items, name) catch continue;
        a[pa.len] = 0;
        const dir_end = std.mem.lastIndexOfScalar(u16, pa, '\\').? + 1;
        const pb = core.path.join(b[0..core.path.max_len], pa[0..dir_end], new_leaf) catch continue;
        b[pb.len] = 0;
        const identity = undo_mod.Identity.at(pa);
        if (!win32.MoveFileExW(a[0..pa.len :0], b[0..pb.len :0], 0).toBool()) {
            failed += 1;
            continue;
        }
        const f = gpa.dupe(u16, pa) catch continue;
        from.append(gpa, f) catch {
            gpa.free(f);
            continue;
        };
        const t = gpa.dupe(u16, pb) catch {
            gpa.free(from.pop().?);
            continue;
        };
        to.append(gpa, t) catch {
            gpa.free(t);
            gpa.free(from.pop().?);
            continue;
        };
        ids.append(gpa, identity) catch {
            gpa.free(from.pop().?);
            gpa.free(to.pop().?);
            continue;
        };
        if (k == 1) first_new = t[t.len - new_leaf.len ..];
    }
    if (from.items.len > 0) {
        const f = from.toOwnedSlice(gpa) catch return;
        const t = to.toOwnedSlice(gpa) catch {
            for (f) |x| gpa.free(x);
            gpa.free(f);
            return;
        };
        const captured = ids.toOwnedSlice(gpa) catch {
            for (f, t) |old, new| {
                gpa.free(old);
                gpa.free(new);
            }
            gpa.free(f);
            gpa.free(t);
            return;
        };
        self.undo.push(gpa, .{ .rename = .{ .from = f, .to = t, .ids = captured } });
    }
    if (failed > 0) self.setNotice("{d} 个项目没有重命名（同名项目已存在或名字太长）", .{failed}, true);
    if (self.search.active) return searchbox.rerun(self);
    if (first_new.len > 0) self.keepOnly(first_new, false);
    self.reloadSilent();
}

fn recordRename(self: *App, from_full: []const u16, to_full: []const u16, identity: ?undo_mod.Identity) void {
    const ids = self.gpa.alloc(?undo_mod.Identity, 1) catch return;
    ids[0] = identity;
    const f = undo_mod.dupeNames(self.gpa, &.{from_full}) catch {
        self.gpa.free(ids);
        return;
    };
    const t = undo_mod.dupeNames(self.gpa, &.{to_full}) catch {
        self.gpa.free(f[0]);
        self.gpa.free(f);
        self.gpa.free(ids);
        return;
    };
    self.undo.push(self.gpa, .{ .rename = .{ .from = f, .to = t, .ids = ids } });
}

/// Delete：删到回收站（可以 Ctrl+Z 还原）。按用户在回收站属性里的设置决定要不要确认框。
pub fn recycleSelection(self: *App) void {
    if (self.selected.count() == 0 or drivesview.active(self) or netview.active(self)) return;
    if (devview.active(self)) return self.invokeOnSelection("delete");
    if (sftpview.active(self)) return sftpview.delete(self);
    if (binview.active(self)) return binview.deleteSelection(self);
    if (recentview.active(self)) return recentview.forgetSelection(self);
    if (zipview.active(self)) return zipview.readOnly(self);
    if (networkview.active(self)) return;
    self.endRename(true);
    var paths: std.ArrayList([:0]const u16) = .empty;
    defer {
        for (paths.items) |p| self.gpa.free(p);
        paths.deinit(self.gpa);
    }
    const buf = self.gpa.create([core.path.max_len + 1]u16) catch return;
    defer self.gpa.destroy(buf);
    var it = self.selected.iterator(.{});
    // “库”这一层：删掉的是库的 .library-ms 文件（库包含的文件夹不动，和资源管理器一样）
    const lib_root = libview.active(self) and !libview.inLibrary(self);
    while (it.next()) |idx| {
        const p = (if (lib_root) libview.fileZ(self, buf, @intCast(idx)) else self.fullPathZ(buf, @intCast(idx))) orelse continue;
        const d = self.gpa.dupeSentinel(u16, p, 0) catch return;
        paths.append(self.gpa, d) catch {
            self.gpa.free(d);
            return;
        };
    }
    if (paths.items.len == 0) return;
    if (recycle.wantsConfirmation() and !confirmRecycle(self, paths.items)) return;
    // 删之前记下：删完焦点落在哪一项；搜索结果里是哪几行（只拿掉它们，不重新搜）
    var next_buf: std.ArrayList(u16) = .empty;
    defer next_buf.deinit(self.gpa);
    const next = self.nextAfterDelete(&next_buf);
    var names: std.ArrayList([]const u16) = .empty;
    defer {
        for (names.items) |n| self.gpa.free(n);
        names.deinit(self.gpa);
    }
    if (self.search.active) {
        var sit = self.selected.iterator(.{});
        while (sit.next()) |idx| {
            const d = self.gpa.dupe(u16, self.list.name(@intCast(idx))) catch break;
            names.append(self.gpa, d) catch {
                self.gpa.free(d);
                break;
            };
        }
    }
    _ = undo_mod.pushRecycled(self, paths.items, false, .new) catch |e| return self.shellFailed(i18n.t("删除"), e);
    if (self.search.active) return self.pruneDeleted(names.items);
    self.keepAfterDelete(next);
    self.reloadSilent();
}

/// 命令面板里选中的命令。
pub fn runCommand(self: *App, cmd: palette_mod.Cmd) void {
    self.runCommandOrErr(cmd) catch |e| self.report(e);
}

fn runCommandOrErr(self: *App, cmd: palette_mod.Cmd) !void {
    switch (cmd) {
        .new_folder => self.newFolder(),
        .new_tab => tabs_mod.openCurrent(self),
        .close_tab => tabs_mod.close(self, self.tabs.active),
        .refresh => try self.refresh(),
        .select_all => self.selectAll(),
        .select_none => {
            self.selected.unsetAll();
            self.invalidate();
        },
        .invert_selection => self.invertSelection(),
        .fullscreen => fullscreen.toggle(self),
        .copy => self.invokeOnSelection("copy"),
        .cut => self.invokeOnSelection("cut"),
        .paste => self.pasteHere(),
        .copy_path => self.copyPath(),
        .rename => self.beginRename(),
        .recycle => self.recycleSelection(),
        .delete_permanently => self.deletePermanently(),
        .properties => self.invokeOnSelection("properties"),
        .undo => undo_mod.undo(self),
        .redo => undo_mod.redo(self),
        .back => try self.goBack(),
        .forward => try self.goForward(),
        .up => try self.goUp(),
        .address => addressbar.beginEdit(self),
        .search => searchbox.beginEdit(self),
        .split => split_mod.toggle(self),
        .preview => preview_mod.toggle(self),
        .details_pane => preview_mod.toggleMode(self, .details),
        .view_details => grid.setView(self, .details),
        .view_medium => grid.setView(self, .medium),
        .view_large => grid.setView(self, .large),
        .view_xlarge => grid.setView(self, .xlarge),
        .view_small => grid.setView(self, .small),
        .view_tiles => grid.setView(self, .tiles),
        .view_content => grid.setView(self, .content),
        .view_list => grid.setView(self, .list),
        .recycle_bin => try self.navigate(binview.path, .push),
        .home => try self.navigate(recentview.home_path, .push),
        .recent => try self.navigate(recentview.path, .push),
        .empty_bin => {
            if (!binview.active(self)) try self.navigate(binview.path, .push);
            binview.empty(self);
        },
        .terminal => self.openTerminal(),
        .default_fm_on => if (defaultfm.enable()) {
            self.setNotice("已设为默认文件管理器：Win+E、双击文件夹和驱动器都会打开 zfe", .{}, false);
        } else |e| self.setNotice("设为默认文件管理器失败（{t}）", .{e}, true),
        .default_fm_off => {
            defaultfm.disable();
            self.setNotice("已恢复资源管理器为默认文件管理器", .{}, false);
        },
        .new_window => self.newWindow(),
        .extract_all => if (zipview.active(self)) zipview.extractHere(self, false) else self.setNotice("先打开一个压缩包（.zip）", .{}, false),
        .toggle_hidden => self.setShell(.hidden, !self.view_opts.show_hidden),
        .toggle_protected => self.setShell(.protected, !self.view_opts.show_protected),
        .toggle_ext => self.setShell(.ext, !self.view_opts.show_ext),
        .toggle_check_boxes => self.setShell(.check_boxes, !self.view_opts.check_boxes),
        .toggle_comp_color => self.setShell(.comp_color, !self.view_opts.comp_color),
        .sort_name => self.setSort(.name),
        .sort_modified => self.setSort(.modified),
        .sort_type => self.setSort(.type),
        .sort_size => self.setSort(.size),
        .sort_created => self.setSort(.created),
        .sort_accessed => self.setSort(.accessed),
        .sort_attributes => self.setSort(.attributes),
        .sort_dimensions => self.setSort(.dimensions),
        .sort_rating => self.setSort(.rating),
        .sort_duration => self.setSort(.duration),
        .group_none => self.setGroup(.none),
        .group_name => self.setGroup(.name),
        .group_modified => self.setGroup(.modified),
        .group_type => self.setGroup(.type),
        .group_size => self.setGroup(.size),
        .group_created => self.setGroup(.created),
        .group_accessed => self.setGroup(.accessed),
        .group_dimensions => self.setGroup(.dimensions),
        .group_duration => self.setGroup(.duration),
        .group_authors => self.setGroup(.authors),
        .group_rating => self.setGroup(.rating),
        .choose_columns => {
            // 菜单出现在列标题下面（和右键列标题一样）
            var pt: win32.POINT = .{ .x = @intFromFloat(self.nameRight() * self.dpi / 96), .y = @intFromFloat(self.listTop() * self.dpi / 96) };
            _ = win32.ClientToScreen(self.hwnd, &pt);
            columns_mod.headerMenu(self, pt);
        },
        .fit_columns => {
            for (0..self.columns.n) |i| self.fitColumn(i);
            self.saveColumns();
            self.invalidate();
        },
        .map_drive => netview.mapDrive(self),
        .disconnect_drive => netview.disconnectDrive(self),
        .expand_nav => self.expandNavToCurrent(),
        .toggle_nav_all => {
            self.view_opts.nav_all = !self.view_opts.nav_all;
            settings_mod.writeNavAll(self.view_opts.nav_all);
            self.nav.setShowAll(self.gpa, self.view_opts.nav_all);
            navpane.clampScroll(self);
            self.setNotice("{s}", .{if (self.view_opts.nav_all) i18n.t("导航窗格显示所有文件夹：加上了用户文件夹、控制面板，树里也列隐藏文件夹（和资源管理器共用这个设置）") else i18n.t("导航窗格不再显示所有文件夹")}, false);
            self.invalidate();
        },
        .toggle_nav_expand => {
            self.view_opts.nav_expand = !self.view_opts.nav_expand;
            settings_mod.writeNavExpand(self.view_opts.nav_expand);
            if (self.view_opts.nav_expand) {
                self.revealInNav();
                self.setNotice("导航窗格会展开到打开的文件夹（和资源管理器共用这个设置）", .{}, false);
            } else self.setNotice("导航窗格不再自动展开到打开的文件夹", .{}, false);
        },
        .toggle_folder_sizes => {
            self.folder_sizes = !self.folder_sizes;
            settings_mod.writeFolderSizes(self.folder_sizes);
            if (!self.folder_sizes) {
                self.dir_known.unsetAll();
                self.invalidate();
            } else if (self.path.items.len > 0) try self.refresh();
            if (self.folder_sizes) self.setNotice("“大小”列显示文件夹大小", .{}, false) else self.setNotice("不再显示文件夹大小", .{}, false);
        },
        .theme_system => self.setTheme(.system),
        .theme_light => self.setTheme(.light),
        .theme_dark => self.setTheme(.dark),
        .theme_black => self.setTheme(.black),
        .theme_warm => self.setTheme(.warm),
        .accent_system => self.setSystemAccent(true),
        .accent_zfe => self.setSystemAccent(false),
        .lang_system => self.setLanguage(.system),
        .lang_chinese => self.setLanguage(.chinese),
        .lang_english => self.setLanguage(.english),
        .copy_to_other => self.transferToOther(false),
        .move_to_other => self.transferToOther(true),
        .compare_panes => self.comparePanes(),
        .compress_zip => zipview.compressSelection(self, .zip),
        .compress_tar => zipview.compressSelection(self, .tar),
        .compress_tar_gz => zipview.compressSelection(self, .tar_gz),
        .compress_7z => zipview.compressSelection(self, .sevenz),
        .gallery => try self.navigate(galleryview.path, .push),
        .folder_options => folderopts_mod.open(self),
        .clear_search_history => searchsuggest.clearAll(self),
        .new_library => {
            if (!libview.active(self) or libview.inLibrary(self)) try self.navigate(libview.root, .push);
            libview.newLibrary(self);
        },
        .manage_library => if (libview.active(self)) libview.manageFocused(self) else self.setNotice("先打开一个库（或在“库”里选中一个库）", .{}, false),
        .pin_quick => quickpins.pin(self, true),
        .unpin_quick => quickpins.pin(self, false),
    }
}

// ======================================================================== 设置

fn setTheme(self: *App, m: settings_mod.ThemeMode) void {
    self.theme_mode = m;
    settings_mod.writeTheme(m);
    self.onThemeMaybeChanged();
    self.setNotice("主题：{s}", .{switch (m) {
        .system => i18n.t("跟随系统"),
        .light => i18n.t("浅色"),
        .dark => i18n.t("深色"),
        .black => i18n.t("纯黑"),
        .warm => i18n.t("暖色"),
    }}, false);
}

/// 切换界面语言：马上生效。画的时候才取的文字（菜单、列标题、状态栏……）下一帧就是新语言；
/// 事先算好的（地址栏各段宽度、标题栏、驱动器名、当前列表）在这里重算一遍。
fn setLanguage(self: *App, l: settings_mod.Language) void {
    settings_mod.writeLanguage(l);
    i18n.english = settings_mod.englishFor(l);
    self.nav.relabel(self.gpa);
    addressbar.rebuild(self);
    self.updateTitle();
    self.reloadSilent();
    self.setNotice("{s}", .{switch (l) {
        .system => i18n.t("语言：跟随系统"),
        .chinese => i18n.t("语言：中文"),
        .english => i18n.t("语言：English"),
    }}, false);
}

fn setSystemAccent(self: *App, on: bool) void {
    self.system_accent = on;
    settings_mod.writeSystemAccent(on);
    self.onThemeMaybeChanged();
    self.setNotice("{s}", .{if (on) i18n.t("强调色：跟随系统") else i18n.t("强调色：zfe 蓝色")}, false);
}

fn setShell(self: *App, which: settings_mod.Which, on: bool) void {
    self.setOption(which, on);
}

fn optionLabel(which: settings_mod.Which) []const u8 {
    return switch (which) {
        .hidden => i18n.t("隐藏的项目"),
        .protected => i18n.t("受保护的操作系统文件"),
        .ext => i18n.t("文件扩展名"),
        .check_boxes => i18n.t("项目复选框"),
        .comp_color => i18n.t("彩色的压缩 / 加密文件名"),
        .info_tip => i18n.t("提示信息"),
        .single_click => i18n.t("单击打开项目"),
        .icons_only => i18n.t("只显示图标、不显示缩略图"),
        .status_bar => i18n.t("状态栏"),
        .confirm_delete => i18n.t("删除确认"),
        .new_window => i18n.t("在不同窗口中打开文件夹"),
        .full_path => i18n.t("标题栏里的完整路径"),
        .nav_expand => i18n.t("导航窗格展开到打开的文件夹"),
        .nav_all => i18n.t("导航窗格里的所有文件夹"),
        .hide_empty_drives => i18n.t("隐藏空的驱动器"),
        .preview_handlers => i18n.t("预览窗格里的预览处理程序"),
        .show_recent => i18n.t("最近使用的文件"),
        .show_frequent => i18n.t("常用文件夹"),
    };
}

/// 改一项文件夹选项（同时改了资源管理器的这项设置），读回来确认，再让界面跟上。
pub fn setOption(self: *App, which: settings_mod.Which, on: bool) void {
    settings_mod.writeShell(which, on);
    self.onShellMaybeChanged();
    // 读回来确认（组策略可能不让改）
    if (settings_mod.get(self.view_opts, which) != on) return self.setNotice("没能更改“{s}”的设置（可能被组策略锁定）", .{optionLabel(which)}, true);
    const what = optionLabel(which);
    switch (which) {
        .nav_expand => if (on) self.revealInNav(),
        else => {},
    }
    self.setNotice("{s}：{s}（资源管理器里也一样）", .{ what, if (on) i18n.t("开") else i18n.t("关") }, false);
}

pub fn setLaunchTo(self: *App, v: settings_mod.LaunchTo) void {
    settings_mod.writeLaunchTo(v);
    self.onShellMaybeChanged();
    self.setNotice("打开 zfe 时打开：{s}", .{switch (v) {
        .home, .onedrive => i18n.t("主文件夹"),
        .this_pc => i18n.t("此电脑"),
        .downloads => i18n.t("下载"),
    }}, false);
}

/// “还原为默认值”：资源管理器装好时的样子。
pub fn restoreFolderOptions(self: *App) void {
    const d: settings_mod.Shell = settings_mod.defaults;
    inline for (comptime std.enums.values(settings_mod.Which)) |w| {
        const want = settings_mod.get(d, w);
        if (settings_mod.get(self.view_opts, w) != want) settings_mod.writeShell(w, want);
    }
    if (self.view_opts.launch_to != d.launch_to) settings_mod.writeLaunchTo(d.launch_to);
    self.onShellMaybeChanged();
    self.setNotice("文件夹选项已还原为默认值", .{}, false);
}

/// 导航窗格展开到当前文件夹并滚到它（Ctrl+Shift+E；开了“展开到打开的文件夹”时每次换文件夹都做）。
fn revealInNav(self: *App) void {
    if (self.split.other_in or self.path.items.len == 0) return;
    const i = self.nav.reveal(self.gpa, self.path.items) orelse return;
    navpane.scrollTo(self, i);
    self.invalidate();
}

pub fn expandNavToCurrent(self: *App) void {
    self.revealInNav();
}

/// 重读资源管理器的显示设置；隐藏规则变了就就地重新过滤两栏（后台标签页切过去时会重扫）。
fn onShellMaybeChanged(self: *App) void {
    const s = settings_mod.readShell();
    const old = self.view_opts;
    self.view_opts = s;
    if (s.nav_all != old.nav_all) {
        self.nav.setShowAll(self.gpa, s.nav_all);
        navpane.clampScroll(self);
        self.invalidate();
    }
    if (s.show_ext != old.show_ext or s.check_boxes != old.check_boxes or s.comp_color != old.comp_color or s.single_click != old.single_click) self.invalidate();
    if (s.full_path != old.full_path) self.updateTitle();
    self.nav.hide_empty = s.hide_empty_drives;
    if (s.status_bar != old.status_bar) self.onLayoutChanged();
    if (s.icons_only != old.icons_only) self.invalidate();
    if (s.preview_handlers != old.preview_handlers) preview_mod.reload(self);
    // 这几项决定列出哪些东西：当前正好在相关的地方就重新列一遍
    if (s.hide_empty_drives != old.hide_empty_drives and self.path.items.len == 0) self.resort();
    if (s.show_recent != old.show_recent and recentview.isHomePath(self.path.items)) self.refresh() catch |e| self.report(e);
    // 常用文件夹在不在快速访问文件夹里由系统按这个设置决定：重读一遍快速访问（读完会刷新主文件夹）
    if (s.show_frequent != old.show_frequent) quickpins.refresh(self, true);
    if (s.show_hidden == old.show_hidden and s.show_protected == old.show_protected) return;
    entries.setVisibility(s.visibility());
    self.refilter();
    if (split_mod.isOn(self)) {
        const saved = split_mod.enter(self);
        self.refilter();
        split_mod.leave(self, saved);
    }
    self.invalidate();
}

/// 按当前隐藏规则重建显示顺序；被藏起来的项同时取消选中（不能对看不见的东西做操作）。
fn refilter(self: *App) void {
    const focus_idx: ?u32 = if (self.focus) |row| (if (row < self.list.rows()) self.rowIdx(row) else null) else null;
    self.sortList() catch return;
    const vis = entries.getVisibility();
    const attrs = self.list.items.items(.attrs);
    for (attrs, 0..) |a, i| {
        if (i < self.selected.bit_length and !vis.shows(a)) self.selected.unset(i);
    }
    self.focus = if (focus_idx) |want| (if (std.mem.indexOfScalar(u32, self.list.order.items, want)) |r| @intCast(r) else null) else null;
    if (self.focus == null and self.list.rows() > 0) self.focus = 0;
    self.anchor = self.focus;
    if (self.focus != null) self.ensureVisible();
}

/// 列表里显示的名字（按设置去掉已知类型的扩展名）。
pub fn displayName(self: *App, name: []const u16, a: entries.Attributes) []const u16 {
    if (drivesview.active(self)) return drivesview.displayName(name); // 此电脑：“卷标 (C:)”
    return settings_mod.displayName(&self.ext_cache, self.view_opts.show_ext, name, a.DIRECTORY);
}

/// 复制路径（Ctrl+Shift+C，资源管理器的“复制路径”）：选中项的完整路径加引号，一行一个；没选中时复制当前文件夹。
pub fn copyPath(self: *App) void {
    var text: std.ArrayList(u16) = .empty;
    defer text.deinit(self.gpa);
    const buf = self.gpa.create([core.path.max_len + 1]u16) catch return;
    defer self.gpa.destroy(buf);
    var count: usize = 0;
    var it = self.selected.iterator(.{});
    while (it.next()) |idx| {
        // 回收站：原来的完整路径；压缩包里：压缩包路径接上里面的相对路径（“…\a.zip\内层\b.txt”）
        var owned: ?[]u16 = null;
        defer if (owned) |o| self.gpa.free(o);
        const p: []const u16 = if (binview.active(self))
            self.list.name(@intCast(idx))
        else if (sftpview.active(self)) blk: {
            owned = sftpview.childPath(self, self.list.name(@intCast(idx))) catch continue;
            break :blk owned.?;
        } else if (zipview.active(self))
            (core.path.join(buf[0..core.path.max_len], self.path.items, self.list.name(@intCast(idx))) catch continue)
        else
            (self.fullPathZ(buf, @intCast(idx)) orelse continue);
        if (count > 0) text.appendSlice(self.gpa, L("\r\n")) catch return;
        text.append(self.gpa, '"') catch return;
        text.appendSlice(self.gpa, p) catch return;
        text.append(self.gpa, '"') catch return;
        count += 1;
    }
    if (count == 0) {
        if (drivesview.active(self) or self.flatView()) return;
        text.append(self.gpa, '"') catch return;
        text.appendSlice(self.gpa, self.path.items) catch return;
        text.append(self.gpa, '"') catch return;
    }
    text.append(self.gpa, 0) catch return;
    const bytes = text.items.len * 2;
    const mem = win32.GlobalAlloc(win32.GMEM_MOVEABLE, bytes) orelse return;
    const dst: [*]u16 = @ptrCast(@alignCast(win32.GlobalLock(mem) orelse {
        _ = win32.GlobalFree(mem);
        return;
    }));
    @memcpy(dst[0..text.items.len], text.items);
    _ = win32.GlobalUnlock(mem);
    if (!win32.OpenClipboard(self.hwnd).toBool()) {
        _ = win32.GlobalFree(mem);
        return self.setNotice("剪贴板被别的程序占用，没能复制路径", .{}, true);
    }
    _ = win32.EmptyClipboard();
    if (win32.SetClipboardData(win32.CF_UNICODETEXT, mem) == null) _ = win32.GlobalFree(mem);
    _ = win32.CloseClipboard();
    self.setNotice("已复制 {d} 个路径", .{@max(count, 1)}, false);
}

/// 在当前文件夹打开终端：优先 Windows Terminal（wt.exe -d），没有就开 PowerShell。
fn openTerminal(self: *App) void {
    if (self.path.items.len == 0 or self.flatView() or netview.active(self) or self.path.items.len > core.path.max_len) return;
    var dir: [core.path.max_len + 1]u16 = undefined;
    @memcpy(dir[0..self.path.items.len], self.path.items);
    dir[self.path.items.len] = 0;
    const d = dir[0..self.path.items.len :0];
    var args: [core.path.max_len + 8]u16 = undefined;
    const pre = L("-d \"");
    @memcpy(args[0..pre.len], pre);
    @memcpy(args[pre.len..][0..d.len], d);
    // 以 \ 结尾的盘符根目录：引号前的反斜杠会被当成转义，多补一个
    var n = pre.len + d.len;
    if (d[d.len - 1] == '\\') {
        args[n] = '\\';
        n += 1;
    }
    args[n] = '"';
    args[n + 1] = 0;
    const ok = @intFromPtr(win32.ShellExecuteW(self.hwnd, null, L("wt.exe"), args[0 .. n + 1 :0], d, win32.SW_SHOWNORMAL)) > 32;
    if (!ok and @intFromPtr(win32.ShellExecuteW(self.hwnd, null, L("powershell.exe"), null, d, win32.SW_SHOWNORMAL)) <= 32)
        self.setNotice("没能打开终端", .{}, true);
}

/// 新窗口（Ctrl+N）：再开一个 zfe，打开当前文件夹。
fn newWindow(self: *App) void {
    self.newWindowAt(if (self.flatView()) &.{} else self.path.items);
}

/// 新窗口打开 `path`（空 = 此电脑）。
pub fn newWindowAt(self: *App, path: []const u16) void {
    self.newWindowPos(path, null);
}

/// 同上；`pos`（屏幕像素）非空时新窗口的左上角放在那里：CreateProcessW 带 STARTF_USEPOSITION，
/// 新进程第一次用 CW_USEDEFAULT 建重叠窗口时系统用这个位置（STARTUPINFOW 文档里 dwX / dwY 的说明）。
pub fn newWindowPos(self: *App, path: []const u16, pos: ?win32.POINT) void {
    var exe: [core.path.max_len + 1]u16 = undefined;
    const n = win32.GetModuleFileNameW(null, &exe, exe.len);
    if (n == 0 or n >= exe.len) return;
    exe[n] = 0;
    // 命令行：“exe” “路径”（路径以 \ 结尾时多一个 \，免得把后面的引号转义掉）
    var cmd: [2 * core.path.max_len + 8]u16 = undefined;
    var a: usize = 0;
    cmd[a] = '"';
    a += 1;
    @memcpy(cmd[a..][0..n], exe[0..n]);
    a += n;
    cmd[a] = '"';
    a += 1;
    if (path.len > 0 and path.len < core.path.max_len) {
        cmd[a] = ' ';
        cmd[a + 1] = '"';
        a += 2;
        @memcpy(cmd[a..][0..path.len], path);
        a += path.len;
        if (path[path.len - 1] == '\\') {
            cmd[a] = '\\';
            a += 1;
        }
        cmd[a] = '"';
        a += 1;
    }
    cmd[a] = 0;
    var si: std.os.windows.STARTUPINFOW = std.mem.zeroes(std.os.windows.STARTUPINFOW);
    si.cb = @sizeOf(std.os.windows.STARTUPINFOW);
    if (pos) |pt| {
        si.dwFlags = win32.STARTF_USEPOSITION;
        si.dwX = @bitCast(pt.x);
        si.dwY = @bitCast(pt.y);
    }
    var pi: win32.PROCESS_INFORMATION = undefined;
    if (!win32.CreateProcessW(exe[0..n :0], cmd[0..a :0], null, null, .FALSE, 0, null, null, &si, &pi).toBool()) {
        return self.setNotice("没能开新窗口（{t}）", .{std.os.windows.GetLastError()}, true);
    }
    std.os.windows.CloseHandle(pi.hThread);
    std.os.windows.CloseHandle(pi.hProcess);
}

/// 用户在回收站属性里勾了“显示删除确认对话框”时，和资源管理器一样先问一句。
fn confirmRecycle(self: *App, paths: []const [:0]const u16) bool {
    return confirmdlg.askDelete(self, paths.len, false);
}

fn editColors(self: *App, hdc: win32.HDC) win32.LRESULT {
    _ = win32.SetTextColor(hdc, self.pal.edit_text);
    _ = win32.SetBkColor(hdc, self.pal.edit_back);
    if (self.edit_brush == null or self.edit_brush_color != self.pal.edit_back) {
        if (self.edit_brush) |br| _ = win32.DeleteObject(br);
        self.edit_brush = win32.CreateSolidBrush(self.pal.edit_back);
        self.edit_brush_color = self.pal.edit_back;
    }
    return @bitCast(@intFromPtr(self.edit_brush));
}

/// 标题栏 / 任务栏 / Alt+Tab 用的图标：按窗口所在显示器的 DPI 取对应尺寸，高 DPI 下也清楚。
fn setWindowIcons(self: *App, dpi: u32) void {
    const hinst: win32.HINSTANCE = @ptrCast(win32.GetModuleHandleW(null) orelse return);
    for ([_]i32{ win32.SM_CXSMICON, win32.SM_CXICON }, [_]usize{ win32.ICON_SMALL, win32.ICON_BIG }, 0..) |metric, which, i| {
        const icon = win32.appIcon(hinst, metric, dpi) orelse continue;
        _ = win32.SendMessageW(self.hwnd, win32.WM_SETICON, which, @bitCast(@intFromPtr(icon)));
        if (self.app_icons[i]) |old| _ = win32.DestroyIcon(old);
        self.app_icons[i] = icon;
    }
}

// ======================================================================== 窗口过程

fn wndProc(hwnd: win32.HWND, msg: u32, wp: win32.WPARAM, lp: win32.LPARAM) callconv(.winapi) win32.LRESULT {
    if (!benchmode.recording or benchmode.msgs_done) return handleMessage(hwnd, msg, wp, lp);
    const d = benchmode.msg_depth;
    benchmode.msg_depth = d +| 1;
    const t = benchmode.qpc();
    const r = handleMessage(hwnd, msg, wp, lp);
    benchmode.msg_depth = d;
    benchmode.msgTime(msg, d, benchmode.msBetween(t, benchmode.qpc()));
    return r;
}

fn handleMessage(hwnd: win32.HWND, msg: u32, wp: win32.WPARAM, lp: win32.LPARAM) win32.LRESULT {
    if (msg == win32.WM_NCCREATE) {
        const cs: *const win32.CREATESTRUCTW_head = @ptrFromInt(@as(usize, @bitCast(lp)));
        const self: *App = @ptrCast(@alignCast(cs.lpCreateParams.?));
        self.hwnd = hwnd;
        _ = win32.SetWindowLongPtrW(hwnd, win32.GWLP_USERDATA, @bitCast(@intFromPtr(self)));
        self.setWindowIcons(win32.GetDpiForWindow(hwnd));
        return win32.DefWindowProcW(hwnd, msg, wp, lp);
    }
    const ptr = win32.GetWindowLongPtrW(hwnd, win32.GWLP_USERDATA);
    if (ptr == 0) return win32.DefWindowProcW(hwnd, msg, wp, lp);
    const self: *App = @ptrFromInt(@as(usize, @bitCast(ptr)));
    // 标题栏按钮由 DWM 画在扩展出来的框架里，命中、悬停、按下都先交给它（文档要求先调）
    var dwm_r: win32.LRESULT = 0;
    if (win32.DwmDefWindowProc(hwnd, msg, wp, lp, &dwm_r).toBool()) return dwm_r;
    if (msg == win32.WM_NCCALCSIZE and wp != 0) return self.onNcCalcSize(hwnd, wp, lp);
    if (msg == win32.WM_NCHITTEST) return self.onNcHitTest(hwnd, wp, lp);
    if ((msg == win32.WM_NCLBUTTONDOWN or msg == win32.WM_NCLBUTTONUP) and self.onNcButton(hwnd, msg, wp)) return 0;
    if (confirmdlg.onMessage(self, msg, wp, lp)) return 0;
    if (transfer.onMessage(self, msg, wp, lp)) return 0;
    if (folderopts_mod.onMessage(self, msg, wp, lp)) return 0;

    switch (msg) {
        win32.WM_GETOBJECT => if (uia.onGetObject(self, wp, lp)) |r| return r,
        uia.WM_UIA => {
            uia.onAction(self, wp, lp);
            return 0;
        },
        win32.WM_PAINT => {
            var ps: win32.PAINTSTRUCT = undefined;
            _ = win32.BeginPaint(hwnd, &ps);
            self.paint();
            _ = win32.EndPaint(hwnd, &ps);
            return 0;
        },
        win32.WM_ERASEBKGND => return 1, // 全部由 Direct2D 绘制，避免闪烁
        win32.WM_SIZE => {
            const w_px = win32.loword(lp);
            const h_px = win32.hiword(lp);
            self.width = self.toDip(w_px);
            self.height = self.toDip(h_px);
            if (self.gfx.rt) |rt| rt.resize(.{ .width = w_px, .height = h_px }) catch self.gfx.discardTarget();
            self.updateCaptionWidth();
            if (self.edit_kind == .address) self.endRename(false); // 输入框不跟着窗口变宽，放弃输入
            self.clampScroll();
            navpane.clampScroll(self);
            self.invalidate();
            return 0;
        },
        win32.WM_DPICHANGED => {
            self.dpi = @floatFromInt(win32.hiword(@as(isize, @bitCast(wp))));
            if (self.gfx.rt) |rt| rt.setDpi(self.dpi, self.dpi);
            self.icons.setScale(self.dpi / 96.0);
            self.icons_big.setScale(self.dpi / 96.0);
            self.setWindowIcons(win32.hiword(@as(isize, @bitCast(wp))));
            const r: *const win32.RECT = @ptrFromInt(@as(usize, @bitCast(lp)));
            _ = win32.SetWindowPos(hwnd, null, r.left, r.top, r.right - r.left, r.bottom - r.top, win32.SWP_NOZORDER | win32.SWP_NOACTIVATE);
            self.syncClientSize();
            self.applyFrame(self.mica); // 扩展的框架高度按像素算，跟着 DPI 变
            return 0;
        },
        win32.WM_DWMCOMPOSITIONCHANGED => {
            // 文档要求合成状态变了以后重新扩展框架
            self.applyFrame(self.mica);
            return 0;
        },
        win32.WM_TIMECHANGE => {
            win32.resetLocalBias();
            self.invalidate();
        },
        win32.WM_SETTINGCHANGE, win32.WM_THEMECHANGED => {
            // 改时区也会广播 WM_SETTINGCHANGE
            win32.resetLocalBias();
            // FileIconInit 的文档：系统图像列表要在 SPI_SETNONCLIENTMETRICS 变了时重新初始化
            if (msg == win32.WM_SETTINGCHANGE and wp == 0x002A) _ = @import("../platform/win/overlays.zig").fileIconInit(false);
            // 用户在“设置”里切换深浅色时会广播 WM_SETTINGCHANGE；重读一次注册表很便宜
            self.onThemeMaybeChanged();
            // 资源管理器里改了“隐藏的项目 / 文件扩展名”也会广播 WM_SETTINGCHANGE；重读一下很便宜
            self.onShellMaybeChanged();
        },
        win32.WM_SETFOCUS, win32.WM_KILLFOCUS => {
            self.focused = msg == win32.WM_SETFOCUS;
            self.invalidate();
            return 0;
        },
        win32.WM_MOUSEMOVE => {
            self.onMouseMove(self.toDip(win32.xParam(lp)), self.toDip(win32.yParam(lp)));
            return 0;
        },
        win32.WM_MOUSELEAVE => {
            self.onMouseLeave();
            return 0;
        },
        win32.WM_MOUSEWHEEL => {
            infotip.hide(self);
            self.onWheel(@bitCast(win32.hiword(@as(isize, @bitCast(wp)))));
            return 0;
        },
        win32.WM_LBUTTONDOWN => {
            infotip.hide(self);
            if (preview_mod.peeking(self)) {
                preview_mod.closePeek(self);
                return 0;
            }
            self.onMouseDown(self.toDip(win32.xParam(lp)), self.toDip(win32.yParam(lp)));
            return 0;
        },
        win32.WM_LBUTTONUP => {
            self.onMouseUp(self.toDip(win32.xParam(lp)), self.toDip(win32.yParam(lp)));
            return 0;
        },
        win32.WM_CAPTURECHANGED => {
            marquee.end(self);
            self.pressed = null;
            self.drag_grab = null;
            self.nav.bar_grab = null;
            self.invalidate();
            return 0;
        },
        win32.WM_RBUTTONDOWN => {
            infotip.hide(self);
            if (preview_mod.peeking(self)) {
                preview_mod.closePeek(self);
                return 0;
            }
            self.onRightDown(self.toDip(win32.xParam(lp)), self.toDip(win32.yParam(lp)));
            return 0;
        },
        win32.WM_COPYDATA => {
            const cd: *const win32.COPYDATASTRUCT = @ptrFromInt(@as(usize, @bitCast(lp)));
            return @intFromBool(tabs_mod.onCopyData(self, cd));
        },
        win32.WM_RBUTTONUP => {
            // 右键按下时为了拖动抓了鼠标；没拖起来就松开了，放掉鼠标，交给 DefWindowProc 发 WM_CONTEXTMENU
            if (self.drag_arm) |a| if (a.right) {
                self.drag_arm = null;
                _ = win32.ReleaseCapture();
            };
            return win32.DefWindowProcW(hwnd, msg, wp, lp);
        },
        win32.WM_CONTEXTMENU => {
            self.onContextMenu(lp);
            return 0;
        },
        win32.WM_INITMENUPOPUP, win32.WM_DRAWITEM, win32.WM_MEASUREITEM, win32.WM_MENUCHAR => {
            // “新建”子菜单和其余菜单分属两个对象，两边都转（各自只认自己的子菜单）
            const a = self.menu_handler_new.handle(msg, wp, lp);
            const b = self.menu_handler.handle(msg, wp, lp);
            if (a orelse b) |r| return r;
        },
        win32.WM_TIMER => {
            if (wp == timer_refresh) {
                // 确认框开着时不重扫（列表一换，选中项就对不上了）：等它关了再说
                if (confirmdlg.active()) return 0;
                _ = win32.KillTimer(hwnd, timer_refresh);
                self.refresh_pending = false;
                self.refreshSilent();
            } else if (wp == infotip.timer_tip) {
                infotip.onTimer(self);
            } else if (wp == marquee.timer_scroll) {
                marquee.onTimer(self);
            } else if (wp == preview_mod.timer_preview) {
                preview_mod.onTimer(self);
            } else if (wp == split_mod.timer_refresh_other) {
                _ = win32.KillTimer(hwnd, split_mod.timer_refresh_other);
                if (self.split.other) |o| o.refresh_pending = false;
                split_mod.refreshOther(self);
            } else if (wp == timer_progress or wp == searchbox.timer_progress) {
                if (wp == timer_progress) transfer.tick(self);
                self.invalidate();
            } else if (wp == searchbox.timer_debounce) {
                searchbox.onDebounce(self);
            } else if (wp == timer_notice) {
                _ = win32.KillTimer(hwnd, timer_notice);
                if (!self.view_opts.status_bar) {
                    self.notice.clearRetainingCapacity();
                    self.invalidate();
                }
            }
            return 0;
        },
        preview_mod.WM_PREVIEW_HOSTED => {
            preview_mod.onHosted(self, @truncate(wp), lp != 0);
            return 0;
        },
        preview_mod.WM_PREVIEW => {
            preview_mod.onDone(self, @ptrFromInt(@as(usize, @bitCast(lp))));
            return 0;
        },
        searchbox.WM_SEARCH => {
            searchbox.onResults(self, wp);
            return 0;
        },
        galleryview.WM_GALLERY => {
            galleryview.onResults(self, wp);
            return 0;
        },
        folderscan.WM_DONE => {
            const scans = self.nav.scans orelse return 0;
            var done = scans.takeDone();
            while (done) |job| {
                done = job.next;
                defer job.destroy();
                if (self.nav.scans == null) continue;
                switch (job.kind) {
                    .sidebar => navpane.onScanDone(self, job),
                    .address => addressbar.onChildDone(self, job),
                }
            }
            return 0;
        },
        galleryview.WM_GALLERY_DONE => {
            galleryview.onDone(self, @ptrFromInt(@as(usize, @bitCast(lp))));
            return 0;
        },
        searchbox.WM_SEARCH_DONE => {
            searchbox.onDone(self, @ptrFromInt(@as(usize, @bitCast(lp))));
            return 0;
        },
        win32.WM_COMMAND => {
            // 搜索框内容变了（EN_CHANGE）
            if (win32.hiword(@as(isize, @bitCast(wp))) == win32.EN_CHANGE and self.edit != null and lp == @as(isize, @bitCast(@intFromPtr(self.edit.?)))) switch (self.edit_kind) {
                .search => searchbox.onChange(self),
                .palette => palette_mod.onChange(self),
                else => {},
            };
            return 0;
        },
        WM_DIR_CHANGED => {
            // 旧目录的通知直接丢弃；连续的通知只会不断推迟同一个定时器
            if (wp == self.watch_tag) {
                self.refresh_pending = true;
                _ = win32.SetTimer(hwnd, timer_refresh, refresh_debounce_ms, null);
            } else if (split_mod.ownsWatchTag(self, wp)) {
                self.split.other.?.refresh_pending = true;
                _ = win32.SetTimer(hwnd, split_mod.timer_refresh_other, refresh_debounce_ms, null);
            }
            return 0;
        },
        WM_DELETE_DONE => {
            self.onDeleteDone(@ptrFromInt(@as(usize, @bitCast(lp))));
            return 0;
        },
        WM_COPY_DONE => {
            self.onCopyDone(@ptrFromInt(@as(usize, @bitCast(lp))));
            return 0;
        },
        quickpins.WM_QUICK_DONE => {
            quickpins.onDone(self, lp);
            return 0;
        },
        win32.WM_ACTIVATEAPP => {
            if (wp == 0) addressbar.cancelChild(self);
            if (wp != 0) quickpins.refresh(self, false); // 可能在资源管理器里改过固定项
        },
        drivesview.WM_VOLINFO => {
            drivesview.onMessage(self, lp);
            return 0;
        },
        networkview.WM_NETWORK_DONE => {
            networkview.onDone(self, lp);
            return 0;
        },
        devview.WM_DEV_DONE => {
            devview.onDone(self, lp);
            return 0;
        },
        sftpview.WM_SFTP_DONE => {
            sftpview.onDone(self, lp);
            return 0;
        },
        sftpview.WM_SFTP_PROGRESS => {
            sftpview.onProgress(self, wp, lp);
            return 0;
        },
        devview.WM_DEV_LIST => {
            devview.onList(self, lp);
            return 0;
        },
        devview.WM_DEV_CHANGE => {
            devview.onChange(self, wp, lp);
            return 0;
        },
        netview.WM_NET_DONE => {
            netview.onDone(self, lp);
            return 0;
        },
        zipview.WM_ZIP_DONE => {
            zipview.onCompressDone(self, @ptrFromInt(@as(usize, @bitCast(lp))));
            return 0;
        },
        WM_RENAME_END => {
            // lParam 是发消息的那个编辑框。只结束它自己：命令面板回车后执行的命令可能马上开了新的编辑框
            // （“新建库”进入重命名），面板编辑框销毁时 WM_KILLFOCUS 排进队列的那条消息不能把新的也结束掉
            const from: usize = @bitCast(lp);
            const cur: usize = if (self.edit) |e| @intFromPtr(e) else 0;
            if (from != 0 and from != cur) return 0;
            self.endEdit(std.enums.fromInt(EditEnd, wp) orelse .cancel);
            return 0;
        },
        win32.WM_CTLCOLOREDIT => return self.editColors(@ptrFromInt(wp)),
        win32.WM_LBUTTONDBLCLK => {
            const hit = self.hitTest(self.toDip(win32.xParam(lp)), self.toDip(win32.yParam(lp)));
            switch (hit) {
                // 单击打开模式下按下那一下已经打开了，双击的第二下不再打开一次
                .row => |row| if (!self.view_opts.single_click) {
                    self.selectOnly(row);
                    self.openSelected() catch |e| self.report(e);
                },
                // 双击按钮 = 连按两次（快速后退两级）
                .button => |b| self.pressButton(b) catch |e| self.report(e),
                .nav_row => navpane.onDoubleClick(self, hit),
                .nav_toggle => navpane.onMouseDown(self, hit),
                // 双击分隔线：左边那一列调到正好放下内容（和资源管理器一样）
                .header_split => |b| {
                    self.col_drag = null;
                    if (b == 0) self.fitName() else self.fitColumn(b - 1);
                    self.saveColumns();
                    self.invalidate();
                },
                else => {},
            }
            return 0;
        },
        win32.WM_MBUTTONUP => {
            if (self.hitTest(self.toDip(win32.xParam(lp)), self.toDip(win32.yParam(lp))) == .pane_other) split_mod.focusOther(self);
            const hit = self.hitTest(self.toDip(win32.xParam(lp)), self.toDip(win32.yParam(lp)));
            switch (hit) {
                .tab, .tab_close => |i| tabs_mod.close(self, i),
                .row => |row| self.openRowInNewTab(row),
                .nav_row => |i| {
                    const p = self.gpa.dupe(u16, self.nav.nodes.items[i].path) catch return 0;
                    defer self.gpa.free(p);
                    tabs_mod.open(self, p);
                },
                else => {},
            }
            return 0;
        },
        win32.WM_XBUTTONUP => {
            const which = win32.hiword(@as(isize, @bitCast(wp)));
            (if (which == win32.XBUTTON1) self.goBack() else self.goForward()) catch |e| self.report(e);
            return 1; // 文档要求处理后返回 TRUE
        },
        win32.WM_KEYDOWN => {
            addressbar.cancelChild(self);
            infotip.hide(self);
            // 和系统一样：用过键盘才画焦点框（鼠标用户看不到那个虚框）
            if (!self.kb_cues) {
                self.kb_cues = true;
                self.invalidate();
            }
            // 保留系统的菜单键和 Shift+F10 → WM_CONTEXTMENU 转换。
            if (wp == win32.VK_APPS or (wp == win32.VK_F10 and keyDown(win32.VK_SHIFT)))
                return win32.DefWindowProcW(hwnd, msg, wp, lp);
            self.onKey(wp) catch |e| self.report(e);
            return 0;
        },
        win32.WM_SYSKEYDOWN => {
            const handled = self.onSysKey(wp) catch |e| blk: {
                self.report(e);
                break :blk true;
            };
            if (handled) return 0;
        },
        win32.WM_CHAR => {
            const ch: u16 = @truncate(wp);
            // 空格键按下时开 / 关了快速预览：这个空格不算按键查找
            if (ch == ' ' and self.eat_space) {
                self.eat_space = false;
                return 0;
            }
            self.eat_space = false;
            if (ch >= 0x20 and ch != 0x7F) self.typeAhead(ch, @bitCast(win32.GetMessageTime()));
            return 0;
        },
        loader_mod.WM_SCAN_DONE => {
            split_mod.onScanDone(self, @ptrFromInt(@as(usize, @bitCast(lp))), onScanDone);
            return 0;
        },
        propcols.WM_PROPS => {
            propcols.onResults(self);
            return 0;
        },
        loader_mod.WM_DIRSIZE => {
            const b: *loader_mod.SizeBatch = @ptrFromInt(@as(usize, @bitCast(lp)));
            const final = wp == 1;
            if (b.owner == self.loader) {
                self.onDirSize(b, final);
            } else if (self.split.other != null and b.owner == self.split.other.?.loader) {
                const sv = split_mod.enter(self);
                self.onDirSize(b, final);
                split_mod.leave(self, sv);
            } else if (final) b.destroy(self.gpa);
            return 0;
        },
        win32.WM_SETCURSOR => {
            if (win32.loword(lp) == win32.HTCLIENT and (self.nav.drag != null or self.split.drag != null or self.preview.drag != null or self.col_drag != null or self.currentHit() == .header_split or self.currentHit() == .splitter or self.currentHit() == .pane_split or self.currentHit() == .preview_split)) {
                _ = win32.SetCursor(win32.LoadCursorW(null, win32.IDC_SIZEWE));
                return 1;
            }
            // 单击打开：指向项目时是手形（和链接一样）
            if (win32.loword(lp) == win32.HTCLIENT and self.view_opts.single_click and self.currentHit() == .row and !self.folderopts.open) {
                _ = win32.SetCursor(win32.LoadCursorW(null, win32.IDC_HAND));
                return 1;
            }
        },
        icons_mod.WM_ICONS => {
            const a = self.icons.collect();
            const b = self.icons_big.collect();
            if (a or b) self.invalidate();
            return 0;
        },
        win32.WM_DESTROY => {
            uia.shutdown(self);
            devview.clear(self);
            self.nav.stopScans();
            // 剪贴板上如果是我们复制的文件，退出前渲染出来（不是我们的数据对象时它什么也不做）
            _ = win32.OleFlushClipboard();
            self.stopWatcher();
            split_mod.shutdown(self);
            self.search.deinit(self.gpa);
            self.band.deinit(self.gpa);
            self.type_names.deinit();
            self.icons.deinit();
            self.icons_big.deinit();
            self.preview.deinit(self.gpa);
            if (self.drop_target) |t| t.unregister();
            self.drop_target = null;
            binview.clear(self);
            recentview.clear(self);
            for (self.quick_paths.items) |q| self.gpa.free(q);
            self.quick_paths.deinit(self.gpa);
            for (self.fav_paths.items) |q| self.gpa.free(q);
            self.fav_paths.deinit(self.gpa);
            networkview.clearInfo(self);
            self.net_info.deinit(self.gpa);
            zipview.close(self);
            self.ext_cache.deinit();
            self.undo.deinit(self.gpa);
            // 还在跑的复制 / 删除：线程发完成消息失败后自己释放
            transfer.deinit(self);
            self.props.deinit(self.gpa);
            self.suggest.deinit(self.gpa);
            self.gallery.deinit();
            self.col_filter.deinit(self.gpa);
            if (self.xfer.job) |j| j.destroy(); // 冲突对话框还开着：没开始，直接释放
            self.xfer.job = null;
            self.copy_jobs.deinit(self.gpa);
            self.del_jobs.deinit(self.gpa);
            self.clearBatch();
            self.rename_batch.deinit(self.gpa);
            self.cloud.deinit(self.gpa);
            self.libs.deinit();
            win32.PostQuitMessage(0);
            return 0;
        },
        else => {},
    }
    return win32.DefWindowProcW(hwnd, msg, wp, lp);
}

// ======================================================================== 绘制资源

const Gfx = struct {
    d2d: *d2d.Factory,
    dw: *dwrite.Factory,
    /// 文件名：左对齐、末尾省略号
    text: *dwrite.TextFormat,
    /// 大小列：右对齐
    text_right: *dwrite.TextFormat,
    /// 地址栏：左对齐、末尾省略号
    address: *dwrite.TextFormat,
    /// 列表中央的提示（空文件夹、出错）
    hint: *dwrite.TextFormat,
    /// 对话框标题（Win11 ContentDialog：20 DIP 半粗）和正文（14 DIP，自动换行，从上往下排）
    dlg_title: *dwrite.TextFormat,
    dlg_body: *dwrite.TextFormat,
    /// 图标视图的文件名：居中、自动换行（长单词也断开）、超出两行末尾省略号
    grid_text: *dwrite.TextFormat,
    grid_ellipsis: *dwrite.InlineObject,
    /// 预览窗格的文本：等宽、自动换行、从左上角排
    mono: *dwrite.TextFormat,
    /// 工具栏图标字形（16 DIP）与排序箭头（8 DIP），居中
    icon: ?*dwrite.TextFormat,
    icon_small: ?*dwrite.TextFormat,
    /// 地址栏各段之间的箭头（10 DIP）
    chevron: ?*dwrite.TextFormat,
    ellipsis: *dwrite.InlineObject,
    rt: ?*d2d.HwndRenderTarget = null,
    brush: ?*d2d.SolidColorBrush = null,
    /// 渲染目标带预乘 alpha（Mica 打开时，透明的像素让 DWM 透出背景材质）
    alpha: bool = false,
    /// 每创建一次渲染目标加一：依附于旧目标的位图（图标）要重建
    target_gen: u32 = 0,

    fn init() !Gfx {
        const f = try d2d.Factory.create();
        errdefer f.release();
        const dw = try dwrite.Factory.create();
        errdefer dw.release();

        var locale_buf: [win32.LOCALE_NAME_MAX_LENGTH]u16 = undefined;
        const n = win32.GetUserDefaultLocaleName(&locale_buf, locale_buf.len);
        const locale: [*:0]const u16 = if (n > 0) locale_buf[0..@intCast(n - 1) :0] else L("en-us");

        // Windows 11 的界面字体是 Segoe UI Variable（Text 光学尺寸用于正文字号），Windows 10 没有就退回 Segoe UI。
        // 中文等字符由 DirectWrite 的系统字体回退自动处理（微软雅黑）。
        const family = if (dw.hasFamily(L("Segoe UI Variable Text"))) L("Segoe UI Variable Text") else L("Segoe UI");
        const icon_family: ?[*:0]const u16 = if (dw.hasFamily(L("Segoe Fluent Icons")))
            L("Segoe Fluent Icons")
        else if (dw.hasFamily(L("Segoe MDL2 Assets")))
            L("Segoe MDL2 Assets")
        else
            null;

        const text = try makeFormat(dw, family, 12, locale, dwrite.TEXT_ALIGNMENT_LEADING);
        errdefer text.release();
        const text_right = try makeFormat(dw, family, 12, locale, dwrite.TEXT_ALIGNMENT_TRAILING);
        errdefer text_right.release();
        const address = try makeFormat(dw, family, 12, locale, dwrite.TEXT_ALIGNMENT_LEADING);
        errdefer address.release();
        const hint = try makeFormat(dw, family, 14, locale, dwrite.TEXT_ALIGNMENT_CENTER);
        errdefer hint.release();
        const title_family = if (dw.hasFamily(L("Segoe UI Variable Display"))) L("Segoe UI Variable Display") else family;
        const dlg_title = try dw.createTextFormat(title_family, dwrite.FONT_WEIGHT_SEMI_BOLD, 20, locale);
        errdefer dlg_title.release();
        try dlg_title.setTextAlignment(dwrite.TEXT_ALIGNMENT_LEADING);
        try dlg_title.setParagraphAlignment(dwrite.PARAGRAPH_ALIGNMENT_CENTER);
        try dlg_title.setWordWrapping(dwrite.WORD_WRAPPING_NO_WRAP);
        const dlg_body = try makeFormat(dw, family, 14, locale, dwrite.TEXT_ALIGNMENT_LEADING);
        errdefer dlg_body.release();
        try dlg_body.setParagraphAlignment(dwrite.PARAGRAPH_ALIGNMENT_NEAR);
        try dlg_body.setWordWrapping(dwrite.WORD_WRAPPING_EMERGENCY_BREAK);
        const icon: ?*dwrite.TextFormat = if (icon_family) |fam| try makeFormat(dw, fam, 16, locale, dwrite.TEXT_ALIGNMENT_CENTER) else null;
        errdefer if (icon) |i| i.release();
        const icon_small: ?*dwrite.TextFormat = if (icon_family) |fam| try makeFormat(dw, fam, 8, locale, dwrite.TEXT_ALIGNMENT_CENTER) else null;
        errdefer if (icon_small) |i| i.release();
        const chevron: ?*dwrite.TextFormat = if (icon_family) |fam| try makeFormat(dw, fam, 10, locale, dwrite.TEXT_ALIGNMENT_CENTER) else null;
        errdefer if (chevron) |i| i.release();

        // 长文件名 / 长路径在末尾显示“…”
        const ellipsis = try dw.createEllipsisTrimmingSign(text);
        errdefer ellipsis.release();
        const trim: dwrite.Trimming = .{ .granularity = dwrite.TRIMMING_GRANULARITY_CHARACTER };
        try text.setTrimming(trim, ellipsis);
        try address.setTrimming(trim, ellipsis);

        const grid_text = try makeFormat(dw, family, 12, locale, dwrite.TEXT_ALIGNMENT_CENTER);
        errdefer grid_text.release();
        try grid_text.setParagraphAlignment(dwrite.PARAGRAPH_ALIGNMENT_NEAR);
        try grid_text.setWordWrapping(dwrite.WORD_WRAPPING_EMERGENCY_BREAK);
        const grid_ellipsis = try dw.createEllipsisTrimmingSign(grid_text);
        errdefer grid_ellipsis.release();
        try grid_text.setTrimming(trim, grid_ellipsis);

        const mono_family = if (dw.hasFamily(L("Cascadia Mono"))) L("Cascadia Mono") else L("Consolas");
        const mono = try makeFormat(dw, mono_family, 12, locale, dwrite.TEXT_ALIGNMENT_LEADING);
        errdefer mono.release();
        try mono.setParagraphAlignment(dwrite.PARAGRAPH_ALIGNMENT_NEAR);
        try mono.setWordWrapping(dwrite.WORD_WRAPPING_WRAP);

        return .{
            .d2d = f,
            .mono = mono,
            .dw = dw,
            .text = text,
            .text_right = text_right,
            .address = address,
            .hint = hint,
            .dlg_title = dlg_title,
            .dlg_body = dlg_body,
            .grid_text = grid_text,
            .grid_ellipsis = grid_ellipsis,
            .icon = icon,
            .icon_small = icon_small,
            .chevron = chevron,
            .ellipsis = ellipsis,
        };
    }

    fn makeFormat(dw: *dwrite.Factory, family: [*:0]const u16, size: f32, locale: [*:0]const u16, align_: u32) !*dwrite.TextFormat {
        const f = try dw.createTextFormat(family, dwrite.FONT_WEIGHT_NORMAL, size, locale);
        errdefer f.release();
        try f.setTextAlignment(align_);
        try f.setParagraphAlignment(dwrite.PARAGRAPH_ALIGNMENT_CENTER);
        try f.setWordWrapping(dwrite.WORD_WRAPPING_NO_WRAP);
        return f;
    }

    fn deinit(g: *Gfx) void {
        g.discardTarget();
        g.ellipsis.release();
        g.grid_ellipsis.release();
        g.grid_text.release();
        g.mono.release();
        if (g.icon_small) |i| i.release();
        if (g.chevron) |i| i.release();
        if (g.icon) |i| i.release();
        g.hint.release();
        g.dlg_body.release();
        g.dlg_title.release();
        g.address.release();
        g.text_right.release();
        g.text.release();
        g.dw.release();
        g.d2d.release();
    }

    fn ensureTarget(g: *Gfx, hwnd: win32.HWND, dpi: f32) !*d2d.HwndRenderTarget {
        if (g.rt) |rt| return rt;
        var rc: win32.RECT = undefined;
        _ = win32.GetClientRect(hwnd, &rc);
        const pf: d2d.PixelFormat = if (g.alpha) .{ .format = d2d.DXGI_FORMAT_B8G8R8A8_UNORM, .alphaMode = d2d.ALPHA_MODE_PREMULTIPLIED } else .{};
        const rt = try g.d2d.createHwndRenderTarget(&.{ .pixelFormat = pf, .dpiX = dpi, .dpiY = dpi }, &.{
            .hwnd = hwnd,
            .pixelSize = .{ .width = @intCast(rc.right - rc.left), .height = @intCast(rc.bottom - rc.top) },
            .presentOptions = d2d.PRESENT_OPTIONS_NONE,
        });
        errdefer rt.release();
        g.brush = try rt.createSolidColorBrush(.rgb(0));
        g.rt = rt;
        g.target_gen +%= 1;
        return rt;
    }

    fn discardTarget(g: *Gfx) void {
        if (g.brush) |b| b.release();
        if (g.rt) |rt| rt.release();
        g.brush = null;
        g.rt = null;
    }
};

// ======================================================================== 绘制

/// 一帧内的绘制上下文：一个画刷反复改颜色，比为每种颜色建一个画刷更省 GPU 资源。
pub const Painter = struct {
    rt: *d2d.HwndRenderTarget,
    brush: *d2d.SolidColorBrush,
    /// 文字排版缓存（见 textcache.zig）；没有时每次 DrawText
    tc: ?*textcache.Cache = null,
    dw: ?*dwrite.Factory = null,
    gpa: ?std.mem.Allocator = null,

    pub fn b(p: Painter) *d2d.Brush {
        return p.brush.asBrush();
    }
    pub fn fill(p: Painter, r: d2d.RectF, c: d2d.ColorF) void {
        p.brush.setColor(c);
        p.rt.fillRectangle(r, p.b());
    }
    pub fn fillRound(p: Painter, r: d2d.RectF, radius: f32, c: d2d.ColorF) void {
        p.brush.setColor(c);
        p.rt.fillRoundedRectangle(.{ .rect = r, .radiusX = radius, .radiusY = radius }, p.b());
    }
    pub fn strokeRound(p: Painter, r: d2d.RectF, radius: f32, c: d2d.ColorF, w: f32) void {
        p.brush.setColor(c);
        p.rt.drawRoundedRectangle(.{ .rect = r, .radiusX = radius, .radiusY = radius }, p.b(), w);
    }
    pub fn hline(p: Painter, x0: f32, x1: f32, y: f32, c: d2d.ColorF) void {
        p.brush.setColor(c);
        p.rt.drawLine(.{ .x = x0, .y = y }, .{ .x = x1, .y = y }, p.b(), 1);
    }
    pub fn vline(p: Painter, x: f32, y0: f32, y1: f32, c: d2d.ColorF) void {
        p.brush.setColor(c);
        p.rt.drawLine(.{ .x = x, .y = y0 }, .{ .x = x, .y = y1 }, p.b(), 1);
    }
    pub fn text(p: Painter, s: []const u16, f: *dwrite.TextFormat, r: d2d.RectF, c: d2d.ColorF) void {
        const t0 = if (benchmode.profile) benchmode.qpc() else 0;
        defer if (benchmode.profile) {
            benchmode.text_ticks += benchmode.qpc() - t0;
        };
        p.brush.setColor(c);
        const opts = d2d.DRAW_TEXT_OPTIONS_CLIP | d2d.DRAW_TEXT_OPTIONS_ENABLE_COLOR_FONT;
        // 和 DrawText 一样：布局框就是 r，原点在左上角，CLIP 裁到这个框
        if (p.tc) |tc| if (tc.get(p.gpa.?, p.dw.?, s, f, r.right - r.left, r.bottom - r.top)) |layout| {
            p.rt.drawTextLayout(.{ .x = r.left, .y = r.top }, layout, p.b(), opts);
            return;
        };
        p.rt.drawText(s, f, r, p.b(), opts);
    }
};

fn paint(self: *App) void {
    const frame_t0 = if (self.bench != null) benchmode.qpc() else 0;
    const first = if (self.bench) |b| b.first_frame_ms == null else false;
    if (first) benchmode.phase("paint_start");
    const rt = self.gfx.ensureTarget(self.hwnd, self.dpi) catch return;
    if (first) benchmode.phase("paint_target");
    self.text_cache.beginFrame(self.gpa);
    const p: Painter = .{ .rt = rt, .brush = self.gfx.brush.?, .tc = &self.text_cache, .dw = self.gfx.dw, .gpa = self.gpa };
    const pal = self.pal;
    const animating = self.stepScrollAnimation();
    const hit = if (self.drop_hit != .none) self.drop_hit else self.currentHit();

    preview_mod.sync(self);
    rt.beginDraw();
    // 标签栏就是标题栏：全透明，露出 DWM 的标题栏颜色（或 Mica Alt）和它画的最小化 / 最大化 / 关闭按钮；
    // 其余是盖在上面的不透明层。透明区域上的字只能用灰度抗锯齿
    rt.clear(.{ .r = 0, .g = 0, .b = 0, .a = 0 });
    p.fill(.{ .left = 0, .top = tabs_h, .right = self.width, .bottom = self.height }, pal.content);
    rt.setTextAntialiasMode(d2d.TEXT_ANTIALIAS_MODE_GRAYSCALE);
    tabs_mod.paint(self, p, hit);
    // 带 alpha 的目标默认是灰度；不透明的区域按系统设置用回 ClearType
    rt.setTextAntialiasMode(if (theme.systemClearType()) d2d.TEXT_ANTIALIAS_MODE_CLEARTYPE else d2d.TEXT_ANTIALIAS_MODE_DEFAULT);
    self.paintToolbar(p, hit);
    navpane.paint(self, p, hit);
    self.paintHeader(p, hit);
    const rows_t0 = if (benchmode.profile) benchmode.qpc() else 0;
    self.paintRows(p, hit);
    if (benchmode.profile) benchmode.rows_ticks += benchmode.qpc() - rows_t0;
    marquee.paint(self, p);
    self.paintScrollbar(p, hit);
    split_mod.paint(self, p);
    preview_mod.paint(self, p);
    self.paintStatus(p);
    preview_mod.paintPeek(self, p);
    palette_mod.paint(self, p);
    searchsuggest.paint(self, p);
    transfer.paint(self, p);
    folderopts_mod.paint(self, p);
    infotip.paint(self, p);
    tabs_mod.paintTear(self, p);
    confirmdlg.paint(self, p);

    const cpu_end = if (self.bench != null) benchmode.qpc() else 0;
    if (first) benchmode.phase("paint_drawn");
    const hr = rt.endDraw();
    if (first) benchmode.phase("paint_presented");
    if (benchmode.profile) benchmode.present_ticks += benchmode.qpc() - cpu_end;
    if (self.bench) |b| self.benchAfterPaint(b, frame_t0, cpu_end);
    uia.sync(self);
    if (hr == d2d.ERR_RECREATE_TARGET) {
        self.gfx.discardTarget();
        self.invalidate();
    } else if (animating) {
        self.invalidate();
    }
}

fn benchAfterPaint(self: *App, b: *benchmode.Startup, frame_t0: i64, cpu_end: i64) void {
    if (b.done) return;
    if (b.first_frame_ms == null) {
        b.first_frame_ms = benchmode.msBetween(benchmode.t0_qpc, benchmode.qpc());
        b.first_frame_start_ms = benchmode.msBetween(benchmode.t0_qpc, frame_t0);
        benchmode.msgs_done = true;
    }
    benchmode.text_misses = self.text_cache.misses;
    b.onFrame(frame_t0, cpu_end);
    switch (self.status) {
        // 这一帧已经画出了完整列表
        .ok => |ok| {
            if (b.mode == .startup) {
                const total = @as(f64, @floatFromInt(ok.elapsed_ns)) / std.time.ns_per_ms;
                const sort = @as(f64, @floatFromInt(ok.sort_ns)) / std.time.ns_per_ms;
                b.report(self.list.len(), total - sort, sort);
                _ = win32.PostMessageW(self.hwnd, win32.WM_CLOSE, 0, 0);
                return;
            }
            // scroll / scroll-grid（和 Arke 一样）：列出后每帧往下滚 40 行（大图标 2 排），滚到底结束
            if (!b.scrolling) {
                b.scrolling = true;
                benchmode.profile = true;
                benchmode.text_ticks = 0;
                benchmode.icon_ticks = 0;
                benchmode.rows_ticks = 0;
                benchmode.present_ticks = 0;
                benchmode.cell_ticks = 0;
                if (b.mode == .@"scroll-grid") grid.setView(self, .large);
                self.jumpTo(0);
            } else if (self.scroll >= self.maxScroll() - 0.5 or self.list.rows() == 0) {
                b.reportScroll(self.list.len(), win32.GetForegroundWindow() == self.hwnd);
                _ = win32.PostMessageW(self.hwnd, win32.WM_CLOSE, 0, 0);
                return;
            } else {
                const rows: f32 = if (b.mode == .scroll) 40 else 2;
                self.jumpTo(self.scroll + rows * self.lineH());
            }
            self.invalidate();
        },
        .failed => _ = win32.PostMessageW(self.hwnd, win32.WM_CLOSE, 0, 0),
        else => {},
    }
}

fn paintToolbar(self: *App, p: Painter, hit: Hit) void {
    const pal = self.pal;
    p.fill(.{ .left = 0, .top = tabs_h, .right = self.width, .bottom = cmdbar.top() }, pal.toolbar);

    // ---- 后退 / 前进 / 上一级 / 刷新
    inline for (comptime std.enums.values(Button)) |b| {
        const r = b.rect();
        const enabled = self.buttonEnabled(b);
        if (enabled) {
            if (self.pressed == b) {
                p.fillRound(r, corner, pal.press);
            } else if (hit == .button and hit.button == b) {
                p.fillRound(r, corner, pal.hover);
            }
        }
        const color = if (enabled) pal.text else pal.text3;
        if (self.gfx.icon) |f| {
            const g = [1]u16{b.glyph()};
            p.text(&g, f, r, color);
        } else {
            const fallback = switch (b) {
                .back => L("←"),
                .forward => L("→"),
                .up => L("↑"),
                .refresh => L("⟳"),
            };
            p.text(fallback, self.gfx.hint, r, color);
        }
    }

    addressbar.paint(self, p, hit);
    searchbox.paint(self, p, hit);
    cmdbar.paint(self, p, hit);
    split_mod.paintButton(self, p, hit);
    preview_mod.paintButton(self, p, hit);

    p.hline(0, self.width, chrome_h - 0.5, pal.line);
}

pub fn paintHeader(self: *App, p: Painter, hit: Hit) void {
    if (self.view != .details) return;
    const pal = self.pal;
    const top = chrome_h;
    const bottom = top + header_h;
    const nr = self.nameRight();
    const cr = self.contentRight();
    const lx = self.listLeft();
    // 0 = 名称，之后是各列
    for (0..@as(usize, self.columns.n) + 1) |i| {
        const left = if (i == 0) lx + 4 else self.colRect(i - 1).left;
        const right = if (i == 0) nr else self.colRect(i - 1).right;
        if (left >= cr) break;
        const kind: ?columns_mod.Kind = if (i == 0) null else self.columns.cols[i - 1].kind;
        const key: ?entries.SortKey = if (kind) |k| columns_mod.sortKey(k) else .name;
        const label = if (kind) |k| self.colLabel(k) else i18n.T("名称");
        const right_align = if (kind) |k| columns_mod.rightAligned(k) else false;
        const cell: d2d.RectF = .{ .left = left, .top = top + 2, .right = @min(right, cr) - 2, .bottom = bottom - 2 };
        const hot_h = (hit == .header and hit.header == i) or (hit == .header_drop and hit.header_drop == i);
        if (hot_h) p.fillRound(cell, corner, pal.hover);
        const text_l = if (i == 0) lx + self.lead() else left + pad;
        if (i == 0 and self.view_opts.check_boxes and self.rowCount() > 0) {
            // 名称标题前的“全选”框：全选时勾上
            drawCheck(p, pal, self.detailCheckRect(top, header_h), self.selected.count() == self.rowCount());
        }
        const tr: d2d.RectF = .{ .left = text_l, .top = top, .right = @min(right, cr) - pad, .bottom = bottom };
        p.text(label, if (right_align) self.gfx.text_right else self.gfx.text, tr, pal.text2);
        // 排序指示：和 Win11 资源管理器一样，小箭头在列标题顶部居中
        if (key != null and self.sort_key == key.?) {
            const chev: d2d.RectF = .{ .left = left, .top = top, .right = @min(right, cr), .bottom = top + 10 };
            if (self.gfx.icon_small) |f| {
                const g = [1]u16{if (self.sort_dir == .asc) glyph_chevron_up else glyph_chevron_down};
                p.text(&g, f, chev, pal.text2);
            } else {
                p.text(if (self.sort_dir == .asc) L("▲") else L("▼"), self.gfx.text, chev, pal.text3);
            }
        }
        // 列分隔线：短竖线，不贯穿整个标题；鼠标在上面（或正在拖）时整条高亮
        colfilter.paintDrop(self, p, @intCast(i), if (i == 0) .{ .left = cell.left, .top = cell.top, .right = nr, .bottom = cell.bottom } else cell, hot_h, hit == .header_drop and hit.header_drop == i);
        if (i > 0) {
            const hot = (hit == .header_split and hit.header_split == i - 1) or (self.col_drag != null and self.col_drag.?.b == i - 1);
            if (hot) p.vline(left - 0.5, top + 4, bottom - 4, pal.accent) else p.vline(left - 0.5, top + 8, bottom - 8, pal.line);
        }
    }
    if (self.splitNameColumn()) {
        // 搜索结果多一列“所在文件夹”，回收站多一列“原位置”（和行里的分法一致）
        const name_left = lx + self.lead();
        const split = name_left + (nr - name_left) * 0.55;
        p.vline(split - pad - 0.5, top + 8, bottom - 8, pal.line);
        p.text(if (self.search.active) i18n.T("所在文件夹") else i18n.T("原位置"), self.gfx.text, .{ .left = split, .top = top, .right = nr - pad, .bottom = bottom }, pal.text2);
    }
    p.hline(lx, self.paneRight(), bottom - 0.5, pal.line);
}

pub fn paintRows(self: *App, p: Painter, hit: Hit) void {
    const pal = self.pal;
    const top = self.listTop();
    const view_h = self.listHeight();
    const nr = self.nameRight();
    const cr = self.contentRight();
    const n = self.rowCount();
    const lx = self.listLeft();

    const pr = self.paneRight();
    p.rt.pushClip(.{ .left = lx, .top = top, .right = pr, .bottom = top + view_h });
    defer p.rt.popClip();

    if (n == 0) {
        const msg: ?[]const u16 = if (self.search.active)
            (if (self.search.running) i18n.T("正在搜索…") else i18n.T("没有与搜索条件匹配的项。"))
        else switch (self.status) {
            .loading => i18n.T("正在读取…"),
            .failed => |e| errorText(e),
            .ok => if (binview.active(self)) i18n.T("回收站是空的") else if (recentview.home(self)) i18n.T("快速访问里没有文件夹，也还没有最近使用的文件") else if (recentview.active(self)) i18n.T("还没有最近使用的文件") else if (libview.inLibrary(self)) i18n.T("这个库是空的") else if (galleryview.active(self)) i18n.T("“图片”里还没有照片和视频") else if (libview.active(self)) i18n.T("没有库") else if (networkview.active(self)) i18n.T("网络上没有找到计算机和设备（对方要打开“网络发现”）") else if (wsl.isRoot(self.path.items)) i18n.T("没有已注册的 WSL 发行版") else if (netview.active(self)) i18n.T("这台计算机上没有共享文件夹") else i18n.T("此文件夹为空"),
            .idle => null,
        };
        if (msg) |m| p.text(m, self.gfx.hint, .{ .left = lx, .top = top, .right = pr, .bottom = top + @min(view_h, 160) }, if (self.status == .failed) pal.err else pal.text2);
        return;
    }

    if (self.view != .details) return grid.paint(self, p, hit);

    const s = self.list.items.slice();
    var ctx: DetailRows = .{
        .self = self,
        .p = p,
        .hit = hit,
        .top = top,
        .nr = nr,
        .cr = cr,
        .lx = lx,
        .attrs = s.items(.attrs),
        .drives_view = drivesview.active(self),
    };
    if (groupview.active(self)) return groupview.paint(self, p, hit, &ctx, DetailRows.atPos);
    const first: u32 = @intFromFloat(@floor(self.scroll / row_h));
    const visible: u32 = @intFromFloat(@ceil(view_h / row_h) + 1);
    const last = @min(n, first +| visible);
    var row = first;
    while (row < last) : (row += 1) ctx.draw(row, top + @as(f32, @floatFromInt(row)) * row_h - self.scroll);
}

/// 详细信息视图的一行（不分组时按行号排，分组时由 groupview 给出位置）。
const DetailRows = struct {
    self: *App,
    p: Painter,
    hit: Hit,
    top: f32,
    nr: f32,
    cr: f32,
    lx: f32,
    attrs: []const entries.Attributes,
    drives_view: bool,
    tbuf: [40]u16 = undefined,
    ebuf: [core.filetype.icon_ext_max]u16 = undefined,

    fn atPos(ctx: *DetailRows, row: u32, pos: groupview.Pos) void {
        ctx.draw(row, ctx.top + pos.y - ctx.self.scroll);
    }

    fn draw(ctx: *DetailRows, row: u32, y: f32) void {
        const self = ctx.self;
        const p = ctx.p;
        const pal = self.pal;
        const hit = ctx.hit;
        const nr = ctx.nr;
        const cr = ctx.cr;
        const lx = ctx.lx;
        const attrs = ctx.attrs;
        const drives_view = ctx.drives_view;
        const tbuf = &ctx.tbuf;
        const ebuf = &ctx.ebuf;
        const idx = self.list.order.items[row];
        const a = attrs[idx];
        const name = self.list.baseName(idx);
        const folder = self.list.folder(idx);
        const selected = self.selected.isSet(idx);
        const is_focus = self.focus == row;
        const hovered = hit == .row and hit.row == row;

        // ---- 背景：圆角高亮，选中时左侧一条强调色竖条（Win11 列表样式）；窗口失焦时变灰
        const bg: d2d.RectF = .{ .left = lx + 4, .top = y + 1, .right = cr - 2, .bottom = y + row_h - 1 };
        if (selected) {
            const c = if (!self.focused) pal.sel_inactive else if (hovered) pal.sel_hover else pal.sel;
            p.fillRound(bg, corner, c);
            // 强调色竖条只画在焦点行上：多选时不至于满屏竖条
            if (self.focused and is_focus) {
                const my = y + row_h / 2;
                p.fillRound(.{ .left = lx + 4, .top = my - 8, .right = lx + 7, .bottom = my + 8 }, 1.5, pal.accent);
            }
        } else if (hovered) {
            p.fillRound(bg, corner, pal.hover);
        }
        // 焦点行没被选中时画一个细框，键盘操作时知道“当前在哪”
        if (is_focus and !selected and self.focused and self.kb_cues) p.strokeRound(insetRect(bg, 0.5), corner, pal.text3, 1);

        // ---- 项目复选框：和资源管理器一样，鼠标停留或选中时才出现
        if (self.view_opts.check_boxes and (selected or hovered)) drawCheck(p, pal, self.detailCheckRect(y, row_h), selected);

        // ---- 图标：系统图标（后台取、按扩展名缓存），还没取到时画矢量占位
        const ix = lx + pad + self.checkSlot();
        const iy = y + row_h / 2;
        const sys_icon = self.drawSystemIcon(p, self.iconAsk(self.list.name(idx), name, a, drives_view, ebuf), ix, iy, if (a.HIDDEN) 0.5 else 1);
        if (sys_icon) {} else if (drives_view) {
            drawDriveIcon(p, pal, ix, iy);
        } else if (a.DIRECTORY) {
            drawFolderIcon(p, pal, ix, iy);
        } else {
            drawFileIcon(p, pal, ix, iy, theme.kindColor(core.filetype.classify(name)));
        }
        if (a.REPARSE_POINT and !drives_view) {
            // 链接 / 联接 / 云端占位符：左下角一个强调色小圆点
            p.brush.setColor(pal.content);
            p.rt.fillEllipse(.{ .point = .{ .x = ix + 3, .y = iy + 5 }, .radiusX = 3.5, .radiusY = 3.5 }, p.b());
            p.brush.setColor(pal.accent);
            p.rt.fillEllipse(.{ .point = .{ .x = ix + 3, .y = iy + 5 }, .radiusX = 2.5, .radiusY = 2.5 }, p.b());
        }

        // ---- 文字
        const text_color = self.nameColor(a);
        const name_left = lx + self.lead();
        if (self.splitNameColumn()) {
            // 搜索结果 / 回收站：名称列再分成“名称 | 所在文件夹（原位置）”
            const split = name_left + (nr - name_left) * 0.55;
            p.text(self.displayName(name, a), self.gfx.text, .{ .left = name_left, .top = y, .right = split - 8, .bottom = y + row_h }, text_color);
            p.text(if (folder.len > 0) folder else if (self.flatView()) &.{} else L("."), self.gfx.text, .{ .left = split, .top = y, .right = nr - 8, .bottom = y + row_h }, pal.text2);
        } else {
            p.text(self.displayName(name, a), self.gfx.text, .{ .left = name_left, .top = y, .right = nr - 8, .bottom = y + row_h }, text_color);
        }
        if (hovered and self.view_opts.single_click) self.underlineName(p, self.displayName(name, a), self.gfx.text, name_left, if (self.splitNameColumn()) name_left + (nr - name_left) * 0.55 - 8 else nr - 8, y + row_h / 2 + 8.5, text_color, false);
        for (self.columns.slice(), 0..) |col, ci| {
            const r = self.colRect(ci);
            if (r.left >= cr) break;
            if (col.kind == .status) {
                if (!drives_view) cloudview.paintStatus(self, p, r.left + pad + 8, y + row_h / 2, a);
                continue;
            }
            const cell_t0 = if (benchmode.profile) benchmode.qpc() else 0;
            const t = self.cellText(col.kind, idx, a, drives_view, tbuf);
            if (benchmode.profile) benchmode.cell_ticks += benchmode.qpc() - cell_t0;
            if (t.len == 0) continue;
            const right_align = columns_mod.rightAligned(col.kind);
            const cell: d2d.RectF = .{ .left = r.left + pad, .top = y, .right = @min(r.right, cr) - (if (right_align) pad else 8), .bottom = y + row_h };
            p.text(t, if (right_align) self.gfx.text_right else self.gfx.text, cell, pal.text2);
        }
    }
};

/// 第 `idx` 个条目在某一列里显示的文字（画行和“调到合适宽度”共用）。
pub fn cellText(self: *App, kind: columns_mod.Kind, idx: u32, a: entries.Attributes, drives_view: bool, buf: *[40]u16) []const u16 {
    const s = self.list.items.slice();
    if (drives_view and kind != .type) return drivesview.cellText(kind, self.list.name(idx), buf);
    switch (kind) {
        .modified, .created, .accessed => {
            const t = switch (kind) {
                .created => s.items(.ctime)[idx],
                .accessed => s.items(.atime)[idx],
                else => s.items(.mtime)[idx],
            };
            if (t == 0) return &.{};
            const dt = localDateTime(t) orelse return &.{};
            return core.format.dateTime(buf, dt);
        },
        .type => {
            if (networkview.typeText(self, idx)) |t| return t;
            if (drives_view) {
                const nm = self.list.name(idx);
                const root: [4:0]u16 = .{ nm[0], ':', '\\', 0 };
                return typename.driveType(&root);
            }
            return self.type_names.get(self.list.baseName(idx), a.DIRECTORY);
        },
        .size => {
            if (a.DIRECTORY and !self.dirSizeKnown(idx)) return &.{};
            return core.format.sizeColumn(buf, s.items(.size)[idx]);
        },
        .attributes => {
            if (drives_view) return &.{};
            return entries.attrLetters(a, buf[0..8]);
        },
        .status => return &.{}, // 画成图标（cloudview.paintStatus）
        .dimensions, .duration, .authors, .title, .tags, .rating => return propcols.cellText(self, kind, idx, buf),
    }
}

/// 列表里的名字是完整路径、不对应当前文件夹的视图（回收站、最近使用的文件）：
/// 不能新建、重命名、粘贴进来，也不算文件夹大小。
pub fn flatView(self: *const App) bool {
    return binview.active(self) or recentview.active(self) or libview.active(self) or networkview.active(self) or galleryview.active(self);
}

/// 不是文件系统路径的视图（回收站、最近使用的文件、库、网络）。
pub fn isVirtualPath(p: []const u16) bool {
    return binview.isBinPath(p) or recentview.isRecentPath(p) or recentview.isHomePath(p) or libview.isLibPath(p) or networkview.isNetworkPath(p) or galleryview.isGalleryPath(p) or wsl.isRoot(p) or devview.isDevPath(p);
}

/// 名称列再分出一列（搜索结果的“所在文件夹”、回收站的“原位置”、最近使用的文件和库里的“所在文件夹”）。
pub fn splitNameColumn(self: *const App) bool {
    return self.search.active or binview.active(self) or self.fullNames();
}

/// 列表里的名字就是完整路径（最近使用的文件、库里面）。
pub fn fullNames(self: *const App) bool {
    return recentview.active(self) or libview.inLibrary(self) or galleryview.active(self);
}

/// 列标题文字（此电脑、回收站、最近使用的文件里有几列换了名字）。
pub fn colLabel(self: *const App, k: columns_mod.Kind) []const u16 {
    if (drivesview.active(self)) {
        if (drivesview.columnLabel(k)) |l| return l;
    }
    if (recentview.home(self) and k == .modified) return i18n.T("日期");
    if (recentview.active(self) and k == .modified) return i18n.T("使用日期");
    return columns_mod.label(k, binview.active(self));
}

pub fn saveColumns(self: *const App) void {
    columns_mod.save(&self.columns, if (self.auto_status) .status else null);
}

/// 最多量多少行（大文件夹里双击分隔线也要立刻有反应）。
const fit_rows_max = 5000;

/// 第 `i` 列调到正好放下标题和内容。
pub fn fitColumn(self: *App, i: usize) void {
    const col = &self.columns.cols[i];
    var buf: [40]u16 = undefined;
    const drives_view = drivesview.active(self);
    var w = self.gfx.dw.measure(self.colLabel(col.kind), self.gfx.text);
    const attrs = self.list.items.items(.attrs);
    for (self.list.order.items[0..@min(self.list.order.items.len, fit_rows_max)]) |idx| {
        w = @max(w, self.gfx.dw.measure(self.cellText(col.kind, idx, attrs[idx], drives_view, &buf), self.gfx.text));
    }
    col.width = @max(columns_mod.min_w, @ceil(w + 2 * pad + 8));
}

/// 名称列调到正好放下最长的名字：第一列跟着让宽度（名称占剩下的宽度）。
fn fitName(self: *App) void {
    if (self.columns.n == 0) return;
    const attrs = self.list.items.items(.attrs);
    var w: f32 = 0;
    for (self.list.order.items[0..@min(self.list.order.items.len, fit_rows_max)]) |idx| {
        w = @max(w, self.gfx.dw.measure(self.displayName(self.list.baseName(idx), attrs[idx]), self.gfx.text));
    }
    const want = self.listLeft() + self.lead() + @max(name_min_w, w + 8);
    const c0 = &self.columns.cols[0];
    c0.width = @max(columns_mod.min_w, c0.width + (self.nameRight() - want));
}

pub fn paintScrollbar(self: *App, p: Painter, hit: Hit) void {
    const active = hit == .scrollbar or self.drag_grab != null;
    const t = self.thumbRect(active) orelse return;
    const pal = self.pal;
    if (grid.horizontal(self)) {
        if (active) p.fillRound(.{ .left = self.listLeft() + 1, .top = t.top - 2, .right = self.contentRight() - 1, .bottom = t.bottom + 2 }, 4, pal.track);
        p.fillRound(t, (t.bottom - t.top) / 2, if (active) pal.thumb_hover else pal.thumb);
        return;
    }
    if (active) {
        p.fillRound(.{ .left = t.left - 2, .top = self.listTop() + 1, .right = t.right + 2, .bottom = self.listTop() + self.listHeight() - 1 }, 4, pal.track);
    }
    p.fillRound(t, (t.right - t.left) / 2, if (active) pal.thumb_hover else pal.thumb);
}

fn paintStatus(self: *App, p: Painter) void {
    const pal = self.pal;
    if (!self.view_opts.status_bar) {
        // 没有状态栏：有提示（出错、操作结果）时在列表底部中间浮起一条，像系统的“吐司”
        if (self.notice.items.len == 0 and self.status != .failed) return;
        var nb: [512]u16 = undefined;
        const msg = if (self.notice.items.len > 0) self.notice.items else self.statusText(&nb);
        const w = @min(self.width - 48, 640);
        const r: d2d.RectF = .{ .left = (self.width - w) / 2, .top = self.height - 48, .right = (self.width + w) / 2, .bottom = self.height - 16 };
        p.fillRound(r, 6, pal.toolbar);
        p.strokeRound(insetRect(r, 0.5), 6, pal.line, 1);
        const is_err = self.status == .failed or self.notice_is_error;
        p.text(msg, self.gfx.text, .{ .left = r.left + 12, .top = r.top, .right = r.right - 12, .bottom = r.bottom }, if (is_err) pal.err else pal.text);
        return;
    }
    const sy = self.height - status_h;
    p.fill(.{ .left = 0, .top = sy, .right = self.width, .bottom = self.height }, pal.content);
    var sbuf: [512]u16 = undefined;
    const st = self.statusText(&sbuf);
    const is_err = self.status == .failed or (self.notice.items.len > 0 and self.notice_is_error);
    // 右边：“详细信息 / 大图标”两个视图切换按钮（Windows 11 资源管理器状态栏右端那两个）
    const hit = self.currentHit();
    var right = self.width - 8;
    var i: usize = 2;
    while (i > 0) {
        i -= 1;
        const icons = i == 1;
        const r = statusViewRect(self, icons);
        const on = if (icons) self.view != .details else self.view == .details;
        const hot = hit == .status_view and hit.status_view == icons;
        if (on) p.fillRound(r, corner, if (hot) pal.sel_hover else pal.sel) else if (hot) p.fillRound(r, corner, pal.hover);
        const cx = (r.left + r.right) / 2;
        const cy = (r.top + r.bottom) / 2;
        if (icons) {
            // 2 × 2 个小方块
            for ([_]f32{ -4.5, 0.5 }) |dx| for ([_]f32{ -4.5, 0.5 }) |dy| {
                p.strokeRound(.{ .left = cx + dx, .top = cy + dy, .right = cx + dx + 4, .bottom = cy + dy + 4 }, 0.8, pal.text, 1);
            };
        } else {
            // 三行：小方块 + 横线
            for ([_]f32{ -4, 0, 4 }) |dy| {
                p.fill(.{ .left = cx - 6, .top = cy + dy - 0.75, .right = cx - 4, .bottom = cy + dy + 0.75 }, pal.text);
                p.fill(.{ .left = cx - 2.5, .top = cy + dy - 0.5, .right = cx + 6, .bottom = cy + dy + 0.5 }, pal.text);
            }
        }
        right = r.left;
    }
    // 读取用时：不抢眼，放在视图按钮左边
    if (self.status == .ok and !self.search.active) {
        var tb: [48]u8 = undefined;
        const ms = @as(f64, @floatFromInt(self.status.ok.elapsed_ns)) / std.time.ns_per_ms;
        const t8 = i18n.bufPrint(&tb, "读取 {d:.2} ms", .{ms}) catch "";
        var tw: [48]u16 = undefined;
        const tn = std.unicode.utf8ToUtf16Le(&tw, t8) catch 0;
        p.text(tw[0..tn], self.gfx.text_right, .{ .left = right - 160, .top = sy, .right = right - 10, .bottom = self.height }, pal.text3);
        right -= 160;
    }
    p.text(st, self.gfx.text, .{ .left = pad, .top = sy, .right = right - 8, .bottom = self.height }, if (is_err) pal.err else pal.text2);
}

/// 状态栏右端的视图切换按钮：`icons` = 大图标，否则详细信息。
fn statusViewRect(self: *const App, icons: bool) d2d.RectF {
    const sy = self.height - status_h;
    const w: f32 = 26;
    const right = self.width - 8 - (if (icons) 0 else w + 2);
    return .{ .left = right - w, .top = sy + 3, .right = right, .bottom = sy + status_h - 3 };
}

/// 列表里一行该用哪个系统图标。
/// `name` 是列表里的名字（搜索结果里是相对路径），`base` 是最后一段。
pub fn iconAsk(self: *App, name_in: []const u16, base: []const u16, a: core.entries.Attributes, drives_view: bool, ebuf: *[core.filetype.icon_ext_max]u16) icons_mod.Ask {
    if (drives_view) {
        if (devview.isDeviceRow(name_in)) return if (devview.parsingOf(name_in)) |ps| .{ .kind = .shell, .id = ps } else .{ .kind = .folder };
        return .{ .kind = .drive, .id = name_in };
    }
    // 设备上的条目没有文件系统路径：文件夹用文件夹图标，文件按扩展名
    if (devview.active(self)) {
        if (a.DIRECTORY) return .{ .kind = .folder };
        return switch (core.filetype.iconKey(ebuf, base)) {
            .per_file => .{ .kind = .ext, .id = L(".file") },
            .ext => |e| .{ .kind = .ext, .id = e },
        };
    }
    // 最近使用的文件：名字是完整路径，拆成所在文件夹 + 名字
    var dir: []const u16 = self.path.items;
    var name = name_in;
    if (networkview.active(self)) return .{ .kind = .shell, .id = L("::{20D04FE0-3AEA-1069-A2D8-08002B30309D}") };
    if (libview.active(self) and !libview.inLibrary(self)) {
        const lib = self.libs.find(name_in) orelse return .{ .kind = .folder };
        const cut = std.mem.lastIndexOfScalar(u16, lib.file, '\\') orelse return .{ .kind = .folder };
        return .{ .kind = .file, .dir = lib.file[0..cut], .id = lib.file[cut + 1 ..] };
    }
    if (self.fullNames()) {
        const cut = std.mem.lastIndexOfScalar(u16, name_in, '\\') orelse return .{ .kind = .folder };
        dir = name_in[0..cut];
        name = name_in[cut + 1 ..];
    }
    // 第三方覆盖图标只问真实的文件系统项目（压缩包里、回收站里的不是）
    const real = dir.len > 0 and !zipview.active(self) and !binview.active(self);
    const ov_dir: []const u16 = if (real) dir else &.{};
    const ov_name: []const u16 = if (real) name else &.{};
    if (a.DIRECTORY) {
        // 只有带“只读”或“系统”属性的文件夹才可能用 desktop.ini 自定义图标
        if (a.READONLY or a.SYSTEM) return .{ .kind = .file, .id = name, .dir = dir, .attrs = win32.FILE_ATTRIBUTE_DIRECTORY, .ov_dir = ov_dir, .ov_name = ov_name };
        return .{ .kind = .folder, .ov_dir = ov_dir, .ov_name = ov_name };
    }
    const link = self.ext_cache.isShortcut(name);
    return switch (core.filetype.iconKey(ebuf, base)) {
        .per_file => .{ .kind = .file, .id = name, .dir = dir, .attrs = win32.FILE_ATTRIBUTE_NORMAL, .link = link, .ov_dir = ov_dir, .ov_name = ov_name },
        .ext => |e| .{ .kind = .ext, .id = e, .link = link, .ov_dir = ov_dir, .ov_name = ov_name },
    };
}

pub fn drawSystemIcon(self: *App, p: Painter, ask: icons_mod.Ask, x: f32, cy: f32, opacity: f32) bool {
    const t0 = if (benchmode.profile) benchmode.qpc() else 0;
    defer if (benchmode.profile) {
        benchmode.icon_ticks += benchmode.qpc() - t0;
    };
    if (!self.icons.draw(p.rt, self.gfx.target_gen, self.dpi / 96.0, ask, x, cy - 8, opacity)) return false;
    self.icons.drawOverlay(p.rt, self.gfx.target_gen, self.dpi / 96.0, ask, x, cy - 8, opacity);
    return true;
}

pub fn insetRect(r: d2d.RectF, d: f32) d2d.RectF {
    return .{ .left = r.left + d, .top = r.top + d, .right = r.right - d, .bottom = r.bottom - d };
}

/// 文件夹：后片 + 标签 + 前片两色，接近 Win11 的文件夹造型。16×14 DIP。
pub fn drawFolderIcon(p: Painter, pal: *const theme.Palette, x: f32, cy: f32) void {
    p.fillRound(.{ .left = x, .top = cy - 7, .right = x + 7, .bottom = cy - 3 }, 1.5, pal.folder_back);
    p.fillRound(.{ .left = x, .top = cy - 5, .right = x + 16, .bottom = cy + 6 }, 1.5, pal.folder_back);
    p.fillRound(.{ .left = x, .top = cy - 3, .right = x + 16, .bottom = cy + 6 }, 1.5, pal.folder);
}

/// 文件：带描边的纸张，底部按类型着色。12×15 DIP。
pub fn drawFileIcon(p: Painter, pal: *const theme.Palette, x: f32, cy: f32, band: ?d2d.ColorF) void {
    const r: d2d.RectF = .{ .left = x + 2.5, .top = cy - 7.5, .right = x + 13.5, .bottom = cy + 7.5 };
    p.fillRound(r, 1.5, pal.page);
    if (band) |c| p.fill(.{ .left = r.left + 0.5, .top = cy + 2, .right = r.right - 0.5, .bottom = r.bottom - 0.5 }, c);
    p.strokeRound(r, 1.5, pal.page_border, 1);
}

/// 驱动器：圆角机身 + 一条指示灯。
pub fn drawDriveIcon(p: Painter, pal: *const theme.Palette, x: f32, cy: f32) void {
    p.fillRound(.{ .left = x, .top = cy - 4, .right = x + 16, .bottom = cy + 5 }, 2, pal.drive);
    p.fillRound(.{ .left = x + 3, .top = cy + 0.5, .right = x + 8, .bottom = cy + 2 }, 0.75, pal.accent);
}

pub fn localDateTime(ft: i64) ?core.format.DateTime {
    // 常见情况：缓存的时区偏移（win32.localBias），不必每行都问一遍系统
    if (win32.localBias(ft)) |bias| if (core.format.fileTimeToUtc(ft + bias)) |dt| return dt;
    const st = win32.fileTimeToLocal(ft) orelse return core.format.fileTimeToUtc(ft);
    return .{
        .year = st.wYear,
        .month = @intCast(st.wMonth),
        .day = @intCast(st.wDay),
        .hour = @intCast(st.wHour),
        .minute = @intCast(st.wMinute),
    };
}

fn errorText(e: dirscan.Error) []const u16 {
    return switch (e) {
        error.AccessDenied => i18n.T("拒绝访问"),
        error.FileNotFound => i18n.T("找不到该位置"),
        error.NotDir => i18n.T("不是文件夹"),
        error.BadPathName => i18n.T("路径无效"),
        error.NameTooLong => i18n.T("路径太长"),
        error.OutOfMemory => i18n.T("内存不足"),
        error.Corrupt => i18n.T("文件系统返回了无法解析的数据"),
        error.Canceled => i18n.T("已取消"),
        error.Unexpected => L("读取失败（未知错误）"),
    };
}

fn statusText(self: *const App, buf: *[512]u16) []const u16 {
    var tmp: [1024]u8 = undefined;
    var w: std.Io.Writer = .fixed(&tmp);
    if (self.search.active) searchbox.statusText(self, &w) else switch (self.status) {
        .idle => i18n.print(&w, "{d} 个项目", .{self.list.rows()}) catch {},
        .loading => w.writeAll(i18n.t("正在读取…")) catch {},
        .ok => |ok| if (self.col_filter.active()) {
            var nb: [128]u8 = undefined;
            _ = ok;
            i18n.print(&w, "显示 {d} / {d} 个项目（按“{s}”筛选，点列标题右边的箭头更改）", .{ self.list.rows(), self.list.shown_dirs + self.list.shown_files, self.col_filter.names(&nb) }) catch {};
        } else {
            // 和资源管理器一样只写项目数；读取用时单独淡淡地放在右边（paintStatus）
            _ = ok;
            i18n.print(&w, "{d} 个项目", .{self.list.rows()}) catch {};
        },
        .failed => |e| {
            const t = errorText(e);
            @memcpy(buf[0..t.len], t);
            return buf[0..t.len];
        },
    }
    const nsel = self.selected.count();
    if (nsel > 0) {
        var bytes: u64 = 0;
        var files: usize = 0;
        const attrs = self.list.items.items(.attrs);
        const sizes = self.list.items.items(.size);
        var it = self.selected.iterator(.{});
        while (it.next()) |i| if (!attrs[i].DIRECTORY) {
            bytes += sizes[i];
            files += 1;
        };
        i18n.print(&w, "      已选择 {d} 个项目", .{nsel}) catch {};
        if (files > 0) {
            w.writeAll("  ") catch {};
            printSize(&w, bytes);
        }
    }
    if (self.del_jobs.items.len > 0) {
        var f: u64 = 0;
        var d: u64 = 0;
        for (self.del_jobs.items) |job| {
            f += job.stats.files.load(.monotonic);
            d += job.stats.dirs.load(.monotonic);
        }
        if (self.del_jobs.items.len > 1) i18n.print(&w, "   {d} 项删除任务", .{self.del_jobs.items.len}) catch {};
        i18n.print(&w, "   正在永久删除… 已删除 {d} 个文件、{d} 个文件夹", .{ f, d }) catch {};
    }
    if (self.copy_jobs.items.len > 0) {
        var f: u64 = 0;
        var d: u64 = 0;
        for (self.copy_jobs.items) |job| {
            f += job.stats.files.load(.monotonic) + job.stats.links.load(.monotonic);
            d += job.stats.dirs.load(.monotonic);
        }
        if (self.copy_jobs.items.len > 1) i18n.print(&w, "   {d} 项复制任务", .{self.copy_jobs.items.len}) catch {};
        i18n.print(&w, "   正在复制… 已复制 {d} 个文件、{d} 个文件夹", .{ f, d }) catch {};
    }
    var n = std.unicode.utf8ToUtf16Le(buf, w.buffered()) catch 0;
    if (self.notice.items.len > 0) {
        const sep = L("   ·   ");
        const take = @min(self.notice.items.len, buf.len - n -| sep.len);
        if (n + sep.len + take <= buf.len) {
            @memcpy(buf[n..][0..sep.len], sep);
            n += sep.len;
            @memcpy(buf[n..][0..take], self.notice.items[0..take]);
            n += take;
        }
    }
    return buf[0..n];
}

fn printSize(w: *std.Io.Writer, bytes: u64) void {
    var size_buf: [40]u16 = undefined;
    const size_w = core.format.sizeHuman(&size_buf, bytes);
    for (size_w) |c| w.writeByte(@intCast(c)) catch {};
}
