//! 预览窗格（Alt+P 或工具栏按钮开关，左边缘可以拖动调整宽度）。
//!
//! 只预览焦点项，换焦点后等 60 ms 不再变化才去取（按住方向键滚动时不会为每一项都读一次盘），
//! 读盘和解码都在后台线程，结果用 WM_PREVIEW 投递回来，过期的直接丢弃：
//!   * 文本：读前 64 KiB，自己判断编码（core/textsniff.zig）转成 UTF-16，用 DirectWrite 等宽字体排版；
//!   * 图片、视频、PDF 等有缩略图处理程序的：IShellItemImageFactory 按窗格大小取缩略图；
//!   * PDF、Office 文档等注册了系统预览处理程序的：交给处理程序（prevhost.zig），它在一个子窗口里自己画；
//!     创建和 DoPreview 可能要几百毫秒，放在专门的线程里做，界面不等它；
//!   * 其他（文件夹、没有缩略图的二进制文件）：系统大图标 + 名称、大小、修改时间。
//!
//! 快速预览（空格键，像 macOS 的 Quick Look / PowerToys Peek）：同一套预览，画在盖住窗口的大面板里；
//! 开着时方向键换文件（面板跟着焦点走），空格 / Esc / 点一下关掉。打开前预览窗格的状态存在 `peek` 里，
//! 关掉时还原（窗格本来开着时，快速预览期间它的位置空着）。

const std = @import("std");
const core = @import("core");
const i18n = core.i18n;
const win32 = @import("../platform/win/win32.zig");
const d2d = @import("../platform/win/d2d.zig");
const dwrite = @import("../platform/win/dwrite.zig");
const nt = @import("../platform/win/nt.zig");
const shell = @import("../platform/win/shell.zig");
const com = @import("../platform/win/com.zig");
const prevhost = @import("../platform/win/prevhost.zig");
const icons = @import("icons.zig");
const detailspane = @import("detailspane.zig");
const App = @import("App.zig");
const drivesview = @import("drivesview.zig");
const devview = @import("devview.zig");

const L = std.unicode.utf8ToUtf16LeStringLiteral;

pub const WM_PREVIEW = win32.WM_APP + 9;
/// 预览处理程序打开完了（wParam = 代号，lParam = 1 成功 / 0 失败）
pub const WM_PREVIEW_HOSTED = win32.WM_APP + 10;
pub const timer_preview: usize = 6;
const settle_ms = 60;

pub const min_w: f32 = 220;
pub const default_w: f32 = 360;
/// 左边缘的拖动热区（半宽）
pub const grip: f32 = 4;
const pad: f32 = 16;
const info_h: f32 = 64;

/// 读多少字节判断和显示
const text_read = 64 * 1024;
/// 最多排版这么多个 UTF-16 单元（排版在界面线程，太长会卡一下）
const text_show = 24 * 1024;

pub const Content = union(enum) {
    none,
    text: struct { chars: []u16, truncated: bool, enc: []const u8 },
    /// `icon`：是系统图标（按原始像素大小画），不是缩略图
    image: struct { img: icons.Image, icon: bool },
    /// 交给系统预览处理程序（CLSID）
    handler: com.GUID,
    failed,

    pub fn deinit(c: *Content, gpa: std.mem.Allocator) void {
        switch (c.*) {
            .text => |t| gpa.free(t.chars),
            .image => |i| gpa.free(i.img.pixels),
            else => {},
        }
        c.* = .none;
    }
};

const Job = struct {
    gpa: std.mem.Allocator,
    hwnd: win32.HWND,
    gen: u32,
    path: [:0]u16,
    dir: bool,
    px: i32,
    /// 详细信息窗格：只要缩略图或图标
    image_only: bool,
    out: Content = .none,
};

/// 右边这块窗格现在是预览还是详细信息（资源管理器里两个只能开一个）。
pub const Mode = enum { preview, details };

pub const Preview = struct {
    on: bool = false,
    mode: Mode = .preview,
    width: f32 = default_w,
    drag: ?f32 = null,
    /// 每换一次预览对象加一；后台结果的代号对不上就丢掉
    gen: u32 = 0,
    /// 正在预览（或等着去取）的完整路径；空 = 没有
    path: std.ArrayList(u16) = .empty,
    dir: bool = false,
    pending: bool = false,
    content: Content = .none,
    bmp: ?*d2d.Bitmap = null,
    bmp_target: u32 = 0,
    layout: ?*dwrite.TextLayout = null,
    layout_w: f32 = 0,
    layout_h: f32 = 0,
    scroll: f32 = 0,
    /// 详细信息窗格放不下时往下滚了多少、最多能滚多少、是对哪一项滚的（换了项目就回到顶上）
    dp_scroll: f32 = 0,
    dp_max: f32 = 0,
    dp_for: ?u32 = null,
    host: Host = .{},
    /// 快速预览开着：存着打开前预览窗格的开关和模式
    peek: ?Saved = null,

    pub const Saved = struct { on: bool, mode: Mode };

    pub fn deinit(pv: *Preview, gpa: std.mem.Allocator) void {
        pv.host.shutdown();
        pv.dropVisuals();
        pv.content.deinit(gpa);
        pv.path.deinit(gpa);
    }

    fn dropVisuals(pv: *Preview) void {
        if (pv.bmp) |b| b.release();
        pv.bmp = null;
        if (pv.layout) |l| l.release();
        pv.layout = null;
    }

    fn reset(pv: *Preview, gpa: std.mem.Allocator) void {
        pv.host.close();
        pv.dropVisuals();
        pv.content.deinit(gpa);
        pv.path.clearRetainingCapacity();
        pv.scroll = 0;
        pv.pending = false;
        pv.gen +%= 1;
    }
};

// ---------------------------------------------------------------- 开关、几何

pub fn toggle(self: *App) void {
    toggleMode(self, .preview);
}

/// Alt+P / Alt+Shift+P：开着的就是这个模式则关掉，否则打开（或从另一个模式切过来）。
pub fn toggleMode(self: *App, m: Mode) void {
    const pv = &self.preview;
    const was = pv.on and pv.mode == m;
    if (pv.on) {
        pv.reset(self.gpa);
        _ = win32.KillTimer(self.hwnd, timer_preview);
    }
    pv.on = !was;
    pv.mode = m;
    self.clampScroll();
    self.invalidate();
}

/// 预览窗格占的宽度（关着是 0）。窗口太窄时让出空间，至少给文件区留 300。
pub fn paneWidth(self: *const App) f32 {
    const on = if (self.preview.peek) |sv| sv.on else self.preview.on;
    if (!on) return 0;
    const avail = self.width - self.nav.width - 300;
    if (avail < min_w) return 0;
    return std.math.clamp(self.preview.width, min_w, avail);
}

/// 预览内容画在哪：快速预览时是大面板，否则是右边的窗格。
pub fn rect(self: *const App) d2d.RectF {
    if (self.preview.peek != null) return peekRect(self);
    return paneRect(self);
}

fn paneRect(self: *const App) d2d.RectF {
    return .{ .left = self.width - paneWidth(self), .top = App.chrome_h, .right = self.width, .bottom = self.height - self.statusH() };
}

pub fn hitTest(self: *const App, x: f32) ?App.Hit {
    if (self.preview.peek != null) return .preview;
    const w = paneWidth(self);
    if (w == 0) return null;
    const l = self.width - w;
    if (@abs(x - l) <= grip) return .preview_split;
    if (x > l) return .preview;
    return null;
}

pub fn startDrag(self: *App, x: f32) void {
    self.preview.drag = x - (self.width - paneWidth(self));
    _ = win32.SetCapture(self.hwnd);
}

pub fn dragTo(self: *App, x: f32) void {
    const grab = self.preview.drag orelse return;
    const max = self.width - self.nav.width - 300;
    self.preview.width = std.math.clamp(self.width - (x - grab), min_w, @max(min_w, max));
    self.invalidate();
}

pub fn onWheel(self: *App, notches: f32) void {
    const pv = &self.preview;
    if (pv.mode == .details) return detailspane.onWheel(self, notches);
    if (pv.content != .text) return;
    const r = rect(self);
    const view_h = r.bottom - r.top - 2 * pad - info_h;
    pv.scroll = std.math.clamp(pv.scroll - notches * 3 * 18, 0, @max(0, pv.layout_h - view_h));
    self.invalidate();
}

/// 工具栏按钮（双栏按钮左边）。
pub fn buttonRect(self: *const App) d2d.RectF {
    const sr = @import("split.zig").buttonRect(self);
    const right = sr.left - 4;
    return .{ .left = right - App.btn_size, .top = sr.top, .right = right, .bottom = sr.bottom };
}

pub fn paintButton(self: *App, p: App.Painter, hit: App.Hit) void {
    const pal = self.pal;
    const r = buttonRect(self);
    if (self.preview.on and self.preview.mode == .preview) {
        p.fillRound(r, App.corner, if (hit == .preview_toggle) pal.sel_hover else pal.sel);
    } else if (hit == .preview_toggle) {
        p.fillRound(r, App.corner, pal.hover);
    }
    // 矢量画：一个圆角框，右边三分之一涂实（预览在右）
    const cx = (r.left + r.right) / 2;
    const cy = (r.top + r.bottom) / 2;
    const icon: d2d.RectF = .{ .left = cx - 8.5, .top = cy - 6.5, .right = cx + 8.5, .bottom = cy + 6.5 };
    p.strokeRound(icon, 2, pal.text, 1.2);
    p.fill(.{ .left = cx + 2, .top = icon.top + 2.5, .right = icon.right - 2.5, .bottom = icon.bottom - 2.5 }, pal.text);
}

// ---------------------------------------------------------------- 快速预览

pub fn peeking(self: *const App) bool {
    return self.preview.peek != null;
}

/// 空格：打开快速预览（焦点项是文件夹也行，显示图标和信息；此电脑里不开）。
pub fn openPeek(self: *App) void {
    const pv = &self.preview;
    if (pv.peek != null or drivesview.active(self) or self.focus == null) return;
    const saved: Preview.Saved = .{ .on = pv.on, .mode = pv.mode };
    if (pv.on) {
        pv.reset(self.gpa);
        _ = win32.KillTimer(self.hwnd, timer_preview);
    }
    pv.peek = saved;
    pv.on = true;
    pv.mode = .preview;
    self.invalidate();
}

pub fn closePeek(self: *App) void {
    const pv = &self.preview;
    const sv = pv.peek orelse return;
    pv.reset(self.gpa);
    _ = win32.KillTimer(self.hwnd, timer_preview);
    pv.peek = null;
    pv.on = sv.on;
    pv.mode = sv.mode;
    self.invalidate();
}

/// 面板：窗口里标签栏以下居中，四周留出一圈能看见后面的列表。
fn peekRect(self: *const App) d2d.RectF {
    const top = App.tabs_h;
    const h = self.height - top;
    const mx = @max(24, self.width * 0.08);
    const my = @max(16, h * 0.05);
    return .{ .left = mx, .top = top + my, .right = @max(mx + 200, self.width - mx), .bottom = @max(top + my + 160, self.height - my) };
}

/// 盖在最上面：先把整个窗口压暗，再画面板。
pub fn paintPeek(self: *App, p: App.Painter) void {
    if (self.preview.peek == null) return;
    const pal = self.pal;
    p.fill(.{ .left = 0, .top = App.tabs_h, .right = self.width, .bottom = self.height }, .{ .r = 0, .g = 0, .b = 0, .a = 0.45 });
    const r = peekRect(self);
    p.fillRound(r, 10, pal.content);
    p.strokeRound(.{ .left = r.left + 0.5, .top = r.top + 0.5, .right = r.right - 0.5, .bottom = r.bottom - 0.5 }, 10, pal.line, 1);
    paintBody(self, p, r);
}

// ---------------------------------------------------------------- 跟随焦点

/// 每帧画之前调用：焦点项变了就安排去取（只比较路径，不读盘）。
pub fn sync(self: *App) void {
    const pv = &self.preview;
    if (pv.peek != null and (self.focus == null or drivesview.active(self))) closePeek(self);
    if (pv.peek == null and paneWidth(self) == 0) {
        // 窗口太窄、窗格让出去了：处理程序的子窗口也得藏起来，不然盖在文件列表上
        pv.host.hide();
        return;
    }
    var buf: [core.path.max_len + 1]u16 = undefined;
    var dir = false;
    const want: []const u16 = blk: {
        if (drivesview.active(self) or devview.active(self)) break :blk &.{}; // 此电脑：不预览驱动器；设备上的文件没有路径
        if (pv.mode == .details) {
            // 详细信息窗格跟着选择走（选中一项才有缩略图），不跟焦点
            const idx = detailspane.target(self) orelse break :blk &.{};
            dir = self.list.items.items(.attrs)[idx].DIRECTORY;
            break :blk self.fullPathZ(&buf, idx) orelse &.{};
        }
        const row = self.focus orelse break :blk &.{};
        if (row >= self.list.order.items.len) break :blk &.{};
        const idx = self.list.order.items[row];
        dir = self.list.items.items(.attrs)[idx].DIRECTORY;
        break :blk self.fullPathZ(&buf, idx) orelse &.{};
    };
    if (std.mem.eql(u16, want, pv.path.items)) return;
    pv.reset(self.gpa);
    if (want.len == 0) return;
    pv.path.appendSlice(self.gpa, want) catch return;
    pv.dir = dir;
    pv.pending = true;
    _ = win32.SetTimer(self.hwnd, timer_preview, settle_ms, null);
}

/// 焦点停稳了：开线程去取。
pub fn onTimer(self: *App) void {
    _ = win32.KillTimer(self.hwnd, timer_preview);
    const pv = &self.preview;
    if (!pv.pending or pv.path.items.len == 0) return;
    const gpa = self.gpa;
    const job = gpa.create(Job) catch return;
    const r = rect(self);
    const scale = self.dpi / 96.0;
    const box = if (pv.mode == .details) detailsImageSide(self) else @max(64, @min(r.right - r.left - 2 * pad, r.bottom - r.top - 2 * pad - info_h));
    job.* = .{
        .gpa = gpa,
        .hwnd = self.hwnd,
        .gen = pv.gen,
        .path = gpa.dupeSentinel(u16, pv.path.items, 0) catch {
            gpa.destroy(job);
            return;
        },
        .dir = pv.dir,
        .px = @intFromFloat(@min(1600, box * scale)),
        .image_only = pv.mode == .details,
    };
    const t = std.Thread.spawn(.{ .stack_size = 256 * 1024 }, work, .{job}) catch {
        gpa.free(job.path);
        gpa.destroy(job);
        return;
    };
    t.detach();
}

/// 收到后台结果。
pub fn onDone(self: *App, job: *Job) void {
    const gpa = self.gpa;
    defer {
        gpa.free(job.path);
        gpa.destroy(job);
    }
    const pv = &self.preview;
    if (job.gen != pv.gen or !pv.on) {
        job.out.deinit(gpa);
        return;
    }
    pv.dropVisuals();
    pv.content.deinit(gpa);
    pv.content = job.out;
    pv.pending = false;
    pv.scroll = 0;
    if (pv.content == .handler and pv.mode == .preview) pv.host.open(self, pv.content.handler, job.path, pv.gen, bodyRect(self));
    self.invalidate();
}

/// 处理程序打开完了：失败就退回图标；它要是把键盘焦点抢走了，拿回来（文件列表还要接着用方向键）。
pub fn onHosted(self: *App, gen: u32, ok: bool) void {
    const pv = &self.preview;
    if (gen != pv.gen) return;
    pv.host.state = if (ok) .ok else .failed;
    if (!ok) pv.host.hide();
    const f = win32.GetFocus();
    if (f != self.hwnd and (self.edit == null or f != self.edit.?)) _ = win32.SetFocus(self.hwnd);
    self.invalidate();
}

// ---------------------------------------------------------------- 后台线程

fn work(job: *Job) void {
    const co = win32.CoInitializeEx(null, win32.COINIT_APARTMENTTHREADED | win32.COINIT_DISABLE_OLE1DDE);
    defer if (co >= 0) win32.CoUninitialize();
    job.out = load(job);
    if (!win32.PostMessageW(job.hwnd, WM_PREVIEW, 0, @bitCast(@intFromPtr(job))).toBool()) {
        job.out.deinit(job.gpa);
        job.gpa.free(job.path);
        job.gpa.destroy(job);
    }
}

fn load(job: *const Job) Content {
    if (job.image_only) {
        var dc: ?win32.HDC = null;
        defer if (dc) |d| {
            _ = win32.DeleteDC(d);
        };
        if (!job.dir) if (thumbOf(job.gpa, &dc, job.path, job.px)) |c| return c;
        return iconOf(job.gpa, &dc, job.path);
    }
    return loadPath(job.gpa, job.path, job.dir, job.px);
}

/// “在预览窗格中显示预览处理程序”（文件夹选项）：关掉时 PDF、Office 这些只显示缩略图或图标。
/// 后台线程读，界面线程改。
pub var use_handlers: std.atomic.Value(bool) = .init(true);

/// 设置变了：丢掉当前预览，按新设置重取。
pub fn reload(self: *App) void {
    use_handlers.store(self.view_opts.preview_handlers, .monotonic);
    self.preview.reset(self.gpa);
    sync(self);
    self.invalidate();
}

/// 预览一个文件（后台线程，需要已初始化 COM）。基准里也直接调用它。
pub fn loadPath(gpa: std.mem.Allocator, path: [:0]const u16, dir: bool, px: i32) Content {
    var dc: ?win32.HDC = null;
    defer if (dc) |d| {
        _ = win32.DeleteDC(d);
    };
    if (dir) return iconOf(gpa, &dc, path);
    const base = path[if (std.mem.lastIndexOfScalar(u16, path, '\\')) |i| i + 1 else 0..];
    const kind = core.filetype.classify(base);
    // 图片、视频这类先要缩略图（它们的字节当文本看没有意义）
    const media = kind == .image or kind == .video or kind == .audio;
    if (media) if (thumbOf(gpa, &dc, path, px)) |c| return c;
    if (!media) if (textOf(gpa, path)) |c| return c;
    if (use_handlers.load(.monotonic)) if (prevhost.clsidFor(path)) |clsid| return .{ .handler = clsid };
    if (!media) if (thumbOf(gpa, &dc, path, px)) |c| return c;
    return iconOf(gpa, &dc, path);
}

fn thumbOf(gpa: std.mem.Allocator, dc: *?win32.HDC, path: [:0]const u16, px: i32) ?Content {
    const hbmp = shell.getImage(path.ptr, px, shell.SIIGBF_THUMBNAILONLY) orelse return null;
    defer _ = win32.DeleteObject(@ptrCast(hbmp));
    const img = icons.hbitmapPixels(gpa, dc, hbmp) orelse return null;
    return .{ .image = .{ .img = img, .icon = false } };
}

fn iconOf(gpa: std.mem.Allocator, dc: *?win32.HDC, path: [:0]const u16) Content {
    const hbmp = shell.getImage(path.ptr, 96, shell.SIIGBF_ICONONLY) orelse return .failed;
    defer _ = win32.DeleteObject(@ptrCast(hbmp));
    const img = icons.hbitmapPixels(gpa, dc, hbmp) orelse return .failed;
    return .{ .image = .{ .img = img, .icon = true } };
}

fn textOf(gpa: std.mem.Allocator, path: [:0]const u16) ?Content {
    const h = win32.CreateFileW(path.ptr, win32.GENERIC_READ, win32.FILE_SHARE_ALL, null, win32.OPEN_EXISTING, win32.FILE_FLAG_SEQUENTIAL_SCAN, null);
    if (h == win32.INVALID_HANDLE_VALUE) return null;
    defer nt.close(h);
    const buf = gpa.alloc(u8, text_read + 1) catch return null;
    defer gpa.free(buf);
    var got: usize = 0;
    while (got < buf.len) {
        var n: u32 = 0;
        if (!win32.ReadFile(h, buf[got..].ptr, @intCast(buf.len - got), &n, null).toBool() or n == 0) break;
        got += n;
    }
    // 多读的一个字节只用来判断“文件是不是比 64 KiB 长”
    const complete = got <= text_read;
    const bytes = buf[0..@min(got, text_read)];
    const s = core.textsniff.sniff(bytes, complete);
    const info = switch (s) {
        .binary => return null,
        .text => |t| t,
    };
    const body = bytes[info.start..];
    var chars = switch (info.enc) {
        .ansi => ansi(gpa, body) orelse return null,
        else => core.textsniff.decodeUnicode(gpa, body, info.enc, complete) catch return null,
    };
    var truncated = !complete;
    if (chars.len > text_show) {
        // 截在换行处，免得最后一行只显示半截
        const cut = std.mem.lastIndexOfScalar(u16, chars[0..text_show], '\n') orelse text_show;
        chars = gpa.realloc(chars, cut) catch chars[0..cut];
        truncated = true;
    }
    return .{ .text = .{ .chars = chars, .truncated = truncated, .enc = info.enc.label(info.bom) } };
}

fn ansi(gpa: std.mem.Allocator, bytes: []const u8) ?[]u16 {
    if (bytes.len == 0) return gpa.alloc(u16, 0) catch null;
    const n = win32.MultiByteToWideChar(win32.CP_ACP, 0, bytes.ptr, @intCast(bytes.len), null, 0);
    if (n <= 0) return null;
    const out = gpa.alloc(u16, @intCast(n)) catch return null;
    _ = win32.MultiByteToWideChar(win32.CP_ACP, 0, bytes.ptr, @intCast(bytes.len), out.ptr, n);
    return out;
}

// ---------------------------------------------------------------- 绘制

pub fn paint(self: *App, p: App.Painter) void {
    const w = paneWidth(self);
    if (w == 0) return;
    const pv = &self.preview;
    const pal = self.pal;
    const r = paneRect(self);
    p.fill(r, pal.content);
    const dragging = pv.drag != null or self.currentHit() == .preview_split;
    if (dragging) p.fill(.{ .left = r.left - 1.5, .top = r.top, .right = r.left + 1.5, .bottom = r.bottom }, pal.accent) else p.vline(r.left, r.top, r.bottom, pal.line);
    // 快速预览开着：内容画在面板里，窗格空着
    if (pv.peek != null) return;
    paintBody(self, p, r);
}

/// 预览内容（窗格或快速预览面板里）。
fn paintBody(self: *App, p: App.Painter, r: d2d.RectF) void {
    const pv = &self.preview;
    const pal = self.pal;

    if (self.gfx.target_gen != pv.bmp_target) {
        // 渲染目标重建过：旧位图作废
        if (pv.bmp) |b| b.release();
        pv.bmp = null;
        pv.bmp_target = self.gfx.target_gen;
    }
    if (pv.mode == .details) return detailspane.paint(self, p, r, detailsImageRect(self), paintDetailsImage);

    const inner: d2d.RectF = .{ .left = r.left + pad, .top = r.top + pad, .right = r.right - pad, .bottom = r.bottom - pad };
    if (pv.path.items.len == 0) {
        p.text(i18n.T("选择要预览的文件"), self.gfx.hint, inner, pal.text3);
        return;
    }
    const body = bodyRect(self);
    paintInfo(self, p, .{ .left = inner.left, .top = body.bottom + 8, .right = inner.right, .bottom = inner.bottom });
    switch (pv.content) {
        .none => if (!pv.pending) p.text(i18n.T("没有预览"), self.gfx.hint, body, pal.text3),
        .failed => p.text(i18n.T("没有预览"), self.gfx.hint, body, pal.text3),
        .image => |im| paintImage(self, p, body, im.img, im.icon),
        .handler => {
            pv.host.place(self, body);
            switch (pv.host.state) {
                .loading => p.text(i18n.T("正在加载预览…"), self.gfx.hint, body, pal.text3),
                .failed => p.text(i18n.T("没有预览"), self.gfx.hint, body, pal.text3),
                else => {},
            }
        },
        .text => |t| paintText(self, p, body, t.chars, t.truncated),
    }
}

/// 详细信息窗格上方缩略图的边长：窗格宽度，最多占窗格高度的四成。
fn detailsImageSide(self: *const App) f32 {
    const r = rect(self);
    return @max(48, @min(r.right - r.left - 2 * pad, (r.bottom - r.top) * 0.4));
}

fn detailsImageRect(self: *const App) d2d.RectF {
    const r = rect(self);
    const side = detailsImageSide(self);
    const cx = (r.left + r.right) / 2;
    return .{ .left = cx - side / 2, .top = r.top + pad, .right = cx + side / 2, .bottom = r.top + pad + side };
}

fn paintDetailsImage(self: *App, p: App.Painter, box: d2d.RectF) void {
    switch (self.preview.content) {
        .image => |im| paintImage(self, p, box, im.img, im.icon),
        else => {},
    }
}

/// 预览内容的区域（下面留出文件信息）。
fn bodyRect(self: *const App) d2d.RectF {
    const r = rect(self);
    return .{ .left = r.left + pad, .top = r.top + pad, .right = r.right - pad, .bottom = r.bottom - pad - info_h };
}

fn paintImage(self: *App, p: App.Painter, box: d2d.RectF, img: icons.Image, icon: bool) void {
    const pv = &self.preview;
    if (pv.bmp == null) {
        pv.bmp = p.rt.createBitmap(.{ .width = img.w, .height = img.h }, img.pixels.ptr, img.w * 4, &.{
            .pixelFormat = .{ .format = d2d.DXGI_FORMAT_B8G8R8A8_UNORM, .alphaMode = d2d.ALPHA_MODE_PREMULTIPLIED },
        }) catch return;
    }
    const scale = self.dpi / 96.0;
    var w = @as(f32, @floatFromInt(img.w)) / scale;
    var h = @as(f32, @floatFromInt(img.h)) / scale;
    const bw = box.right - box.left;
    const bh = box.bottom - box.top;
    // 缩略图放大到填满（最多 2 倍，再大就糊了）；图标按原始大小
    const grow: f32 = if (icon) 1 else 2;
    const fit = @min(grow, @min(bw / w, bh / h));
    w *= fit;
    h *= fit;
    const left = @round((box.left + (bw - w) / 2) * scale) / scale;
    const top = @round((box.top + (bh - h) / 2) * scale) / scale;
    p.rt.drawBitmap(pv.bmp.?, .{ .left = left, .top = top, .right = left + w, .bottom = top + h }, 1, d2d.BITMAP_INTERPOLATION_MODE_LINEAR);
}

fn paintText(self: *App, p: App.Painter, box: d2d.RectF, chars: []const u16, truncated: bool) void {
    const pv = &self.preview;
    const pal = self.pal;
    const w = box.right - box.left;
    if (pv.layout == null or pv.layout_w != w) {
        if (pv.layout) |l| l.release();
        pv.layout = self.gfx.dw.createTextLayout(chars, self.gfx.mono, w, 1e7) catch null;
        pv.layout_w = w;
        pv.layout_h = if (pv.layout) |l| (l.getMetrics() catch std.mem.zeroes(dwrite.TextMetrics)).height else 0;
        if (truncated) pv.layout_h += 28;
    }
    const layout = pv.layout orelse return;
    pv.scroll = std.math.clamp(pv.scroll, 0, @max(0, pv.layout_h - (box.bottom - box.top)));
    p.rt.pushClip(box);
    defer p.rt.popClip();
    p.brush.setColor(pal.text);
    p.rt.drawTextLayout(.{ .x = box.left, .y = box.top - pv.scroll }, layout, p.b(), 0);
    if (truncated) {
        const y = box.top - pv.scroll + pv.layout_h - 22;
        p.text(i18n.T("（只显示文件开头的一部分）"), self.gfx.text, .{ .left = box.left, .top = y, .right = box.right, .bottom = y + 20 }, pal.text3);
    }
}

fn paintInfo(self: *App, p: App.Painter, r: d2d.RectF) void {
    const pal = self.pal;
    const pv = &self.preview;
    p.hline(r.left, r.right, r.top - 4, pal.line);
    const full = pv.path.items;
    const name = full[(std.mem.lastIndexOfScalar(u16, full, '\\') orelse return) + 1 ..];
    p.text(name, self.gfx.text, .{ .left = r.left, .top = r.top + 2, .right = r.right, .bottom = r.top + 24 }, pal.text);
    // 第二行：类型 / 大小 / 编码（取焦点项的已知信息，不读盘）
    const row = self.focus orelse return;
    if (row >= self.list.order.items.len) return;
    const idx = self.list.order.items[row];
    var line: [160]u16 = undefined;
    var n: usize = 0;
    const put = struct {
        fn f(dst: []u16, at: *usize, s: []const u16) void {
            const k = @min(s.len, dst.len - at.*);
            @memcpy(dst[at.*..][0..k], s[0..k]);
            at.* += k;
        }
    }.f;
    var tbuf: [40]u16 = undefined;
    if (pv.dir) {
        put(&line, &n, i18n.T("文件夹"));
    } else {
        put(&line, &n, core.format.sizeHuman(&tbuf, self.list.items.items(.size)[idx]));
    }
    const mt = self.list.items.items(.mtime)[idx];
    if (mt != 0) if (App.localDateTime(mt)) |dt| {
        put(&line, &n, L("  ·  "));
        put(&line, &n, core.format.dateTime(&tbuf, dt));
    };
    switch (pv.content) {
        .text => |t| {
            put(&line, &n, L("  ·  "));
            var eb: [24]u16 = undefined;
            const el = std.unicode.utf8ToUtf16Le(&eb, t.enc) catch 0;
            put(&line, &n, eb[0..el]);
        },
        else => {},
    }
    p.text(line[0..n], self.gfx.text, .{ .left = r.left, .top = r.top + 26, .right = r.right, .bottom = r.top + 48 }, pal.text2);
}

// ---------------------------------------------------------------- 系统预览处理程序

const cmd_open = win32.WM_APP + 1;
const cmd_rect = win32.WM_APP + 2;
const cmd_close = win32.WM_APP + 3;

/// 宿主线程的线程 ID（0 = 还没启动）和它该打开的最新代号。全局：一个进程一个主窗口。
var host_tid: std.atomic.Value(u32) = .init(0);
var host_gen: std.atomic.Value(u32) = .init(0);
var host_brush: ?win32.HBRUSH = null;
var host_brush_color: u32 = 0xFFFFFFFF;

const OpenReq = struct {
    gpa: std.mem.Allocator,
    notify: win32.HWND,
    child: win32.HWND,
    clsid: com.GUID,
    path: [:0]u16,
    gen: u32,
    w: i32,
    h: i32,
};

pub const Host = struct {
    /// 处理程序画在这个子窗口里（它自己的窗口再挂在下面）
    child: ?win32.HWND = null,
    visible: bool = false,
    state: enum { idle, loading, ok, failed } = .idle,
    /// 子窗口当前的位置（物理像素）
    at: win32.RECT = .{ .left = 0, .top = 0, .right = 0, .bottom = 0 },

    fn ensureThread() ?u32 {
        const tid = host_tid.load(.acquire);
        if (tid != 0) return tid;
        const t = std.Thread.spawn(.{ .stack_size = 1024 * 1024 }, hostThread, .{}) catch return null;
        t.detach();
        while (host_tid.load(.acquire) == 0) std.Thread.yield() catch {};
        return host_tid.load(.acquire);
    }

    fn ensureChild(h: *Host, self: *App) ?win32.HWND {
        if (h.child) |c| return c;
        const hinst: win32.HINSTANCE = @ptrCast(win32.GetModuleHandleW(null).?);
        const S = struct {
            var registered = false;
        };
        if (!S.registered) {
            _ = win32.RegisterClassExW(&.{ .style = 0, .lpfnWndProc = childProc, .hInstance = hinst, .lpszClassName = L("zfePreviewHost") });
            S.registered = true;
        }
        h.child = win32.CreateWindowExW(0, L("zfePreviewHost"), L(""), win32.WS_CHILD | win32.WS_CLIPCHILDREN | 0x04000000, 0, 0, 1, 1, self.hwnd, null, hinst, null);
        return h.child;
    }

    fn pxRect(self: *const App, r: d2d.RectF) win32.RECT {
        const k = self.dpi / 96.0;
        return .{ .left = @intFromFloat(@round(r.left * k)), .top = @intFromFloat(@round(r.top * k)), .right = @intFromFloat(@round(r.right * k)), .bottom = @intFromFloat(@round(r.bottom * k)) };
    }

    fn open(h: *Host, self: *App, clsid: com.GUID, path: []const u16, gen: u32, body: d2d.RectF) void {
        const tid = ensureThread() orelse return;
        const child = h.ensureChild(self) orelse return;
        if (host_brush == null or host_brush_color != self.pal.edit_back) {
            if (host_brush) |b| _ = win32.DeleteObject(b);
            host_brush = win32.CreateSolidBrush(self.pal.edit_back);
            host_brush_color = self.pal.edit_back;
        }
        h.at = pxRect(self, body);
        _ = win32.MoveWindow(child, h.at.left, h.at.top, h.at.right - h.at.left, h.at.bottom - h.at.top, .TRUE);
        _ = win32.ShowWindow(child, win32.SW_SHOWNA);
        h.visible = true;
        h.state = .loading;
        const gpa = self.gpa;
        const req = gpa.create(OpenReq) catch return;
        req.* = .{
            .gpa = gpa,
            .notify = self.hwnd,
            .child = child,
            .clsid = clsid,
            .path = gpa.dupeSentinel(u16, path, 0) catch {
                gpa.destroy(req);
                return;
            },
            .gen = gen,
            .w = h.at.right - h.at.left,
            .h = h.at.bottom - h.at.top,
        };
        host_gen.store(gen, .release);
        if (!win32.PostThreadMessageW(tid, cmd_open, 0, @bitCast(@intFromPtr(req))).toBool()) {
            gpa.free(req.path);
            gpa.destroy(req);
        }
    }

    /// 每帧：窗格大小或位置变了就挪子窗口、告诉处理程序新的大小。
    fn place(h: *Host, self: *App, body: d2d.RectF) void {
        const child = h.child orelse return;
        if (h.state == .idle or h.state == .failed) return;
        if (!h.visible) {
            _ = win32.ShowWindow(child, win32.SW_SHOWNA);
            h.visible = true;
        }
        const r = pxRect(self, body);
        if (std.meta.eql(r, h.at)) return;
        h.at = r;
        const w = r.right - r.left;
        const ht = r.bottom - r.top;
        _ = win32.MoveWindow(child, r.left, r.top, w, ht, .TRUE);
        const tid = host_tid.load(.acquire);
        if (tid != 0) _ = win32.PostThreadMessageW(tid, cmd_rect, @intCast(@as(u32, @bitCast(w))), @intCast(ht));
    }

    fn hide(h: *Host) void {
        if (h.child) |c| _ = win32.ShowWindow(c, win32.SW_HIDE);
        h.visible = false;
    }

    /// 换文件或关掉预览窗格：卸载处理程序。
    fn close(h: *Host) void {
        if (h.state == .idle and !h.visible) return;
        h.hide();
        h.state = .idle;
        host_gen.store(host_gen.load(.monotonic) +% 1, .release); // 还在排队的打开请求作废
        const tid = host_tid.load(.acquire);
        if (tid != 0) _ = win32.PostThreadMessageW(tid, cmd_close, 0, 0);
    }

    fn shutdown(h: *Host) void {
        h.close();
        const tid = host_tid.load(.acquire);
        if (tid != 0) _ = win32.PostThreadMessageW(tid, win32.WM_QUIT, 0, 0);
    }
};

fn childProc(hwnd: win32.HWND, msg: u32, wp: win32.WPARAM, lp: win32.LPARAM) callconv(.winapi) win32.LRESULT {
    if (msg == win32.WM_ERASEBKGND) {
        if (host_brush) |b| {
            var rc: win32.RECT = undefined;
            _ = win32.GetClientRect(hwnd, &rc);
            _ = win32.FillRect(@ptrFromInt(@as(usize, wp)), &rc, b);
        }
        return 1;
    }
    return win32.DefWindowProcW(hwnd, msg, wp, lp);
}

/// 宿主线程：STA，自己的消息循环（进程内的处理程序会在这个线程上建窗口）。
fn hostThread() void {
    const co = win32.CoInitializeEx(null, win32.COINIT_APARTMENTTHREADED | win32.COINIT_DISABLE_OLE1DDE);
    defer if (co >= 0) win32.CoUninitialize();
    var msg: win32.MSG = undefined;
    _ = win32.PeekMessageW(&msg, null, 0, 0, win32.PM_NOREMOVE); // 建立消息队列
    host_tid.store(win32.GetCurrentThreadId(), .release);
    var cur: ?*prevhost.Handler = null;
    defer if (cur) |c| c.release();
    while (win32.GetMessageW(&msg, null, 0, 0).toBool()) {
        switch (msg.message) {
            cmd_open => {
                const req: *OpenReq = @ptrFromInt(@as(usize, @bitCast(msg.lParam)));
                defer {
                    req.gpa.free(req.path);
                    req.gpa.destroy(req);
                }
                if (cur) |c| c.release();
                cur = null;
                // 排队期间用户又换了文件：这个不用打开了
                if (req.gen != host_gen.load(.acquire)) continue;
                cur = prevhost.open(req.clsid, req.path, req.child, .{ .left = 0, .top = 0, .right = req.w, .bottom = req.h }) catch null;
                if (cur != null and req.gen != host_gen.load(.acquire)) {
                    cur.?.release();
                    cur = null;
                    continue;
                }
                _ = win32.PostMessageW(req.notify, WM_PREVIEW_HOSTED, req.gen, @intFromBool(cur != null));
            },
            cmd_rect => if (cur) |c| c.setRect(.{ .left = 0, .top = 0, .right = @intCast(msg.wParam), .bottom = @intCast(msg.lParam) }),
            cmd_close => {
                if (cur) |c| c.release();
                cur = null;
            },
            else => {
                _ = win32.TranslateMessage(&msg);
                _ = win32.DispatchMessageW(&msg);
            },
        }
    }
}
