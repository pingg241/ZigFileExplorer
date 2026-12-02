//! 预览窗格（Alt+P 或工具栏按钮开关，左边缘可以拖动调整宽度）。
//!
//! 只预览焦点项，换焦点后等 60 ms 不再变化才去取（按住方向键滚动时不会为每一项都读一次盘），
//! 读盘和解码都在后台线程，结果用 WM_PREVIEW 投递回来，过期的直接丢弃：
//!   * 文本：读前 64 KiB，自己判断编码（core/textsniff.zig）转成 UTF-16，用 DirectWrite 等宽字体排版；
//!   * 图片、视频、PDF 等有缩略图处理程序的：IShellItemImageFactory 按窗格大小取缩略图；
//!   * 其他（文件夹、没有缩略图的二进制文件）：系统大图标 + 名称、大小、修改时间。

const std = @import("std");
const core = @import("core");
const win32 = @import("../platform/win/win32.zig");
const d2d = @import("../platform/win/d2d.zig");
const dwrite = @import("../platform/win/dwrite.zig");
const nt = @import("../platform/win/nt.zig");
const shell = @import("../platform/win/shell.zig");
const icons = @import("icons.zig");
const App = @import("App.zig");

const L = std.unicode.utf8ToUtf16LeStringLiteral;

pub const WM_PREVIEW = win32.WM_APP + 9;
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
    out: Content = .none,
};

pub const Preview = struct {
    on: bool = false,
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

    pub fn deinit(pv: *Preview, gpa: std.mem.Allocator) void {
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
    const pv = &self.preview;
    pv.on = !pv.on;
    if (!pv.on) {
        pv.reset(self.gpa);
        _ = win32.KillTimer(self.hwnd, timer_preview);
    }
    self.clampScroll();
    self.invalidate();
}

/// 预览窗格占的宽度（关着是 0）。窗口太窄时让出空间，至少给文件区留 300。
pub fn paneWidth(self: *const App) f32 {
    if (!self.preview.on) return 0;
    const avail = self.width - self.nav.width - 300;
    if (avail < min_w) return 0;
    return std.math.clamp(self.preview.width, min_w, avail);
}

pub fn rect(self: *const App) d2d.RectF {
    return .{ .left = self.width - paneWidth(self), .top = App.chrome_h, .right = self.width, .bottom = self.height - App.status_h };
}

pub fn hitTest(self: *const App, x: f32) ?App.Hit {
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
    if (self.preview.on) {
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

// ---------------------------------------------------------------- 跟随焦点

/// 每帧画之前调用：焦点项变了就安排去取（只比较路径，不读盘）。
pub fn sync(self: *App) void {
    const pv = &self.preview;
    if (paneWidth(self) == 0) return;
    var buf: [core.path.max_len + 1]u16 = undefined;
    var dir = false;
    const want: []const u16 = blk: {
        if (self.path.items.len == 0) break :blk &.{}; // 此电脑：不预览驱动器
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
    const box = @max(64, @min(r.right - r.left - 2 * pad, r.bottom - r.top - 2 * pad - info_h));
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
    return loadPath(job.gpa, job.path, job.dir, job.px);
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
    const r = rect(self);
    p.fill(r, pal.content);
    const dragging = pv.drag != null or self.currentHit() == .preview_split;
    if (dragging) p.fill(.{ .left = r.left - 1.5, .top = r.top, .right = r.left + 1.5, .bottom = r.bottom }, pal.accent) else p.vline(r.left, r.top, r.bottom, pal.line);

    const inner: d2d.RectF = .{ .left = r.left + pad, .top = r.top + pad, .right = r.right - pad, .bottom = r.bottom - pad };
    if (pv.path.items.len == 0) {
        p.text(L("选择要预览的文件"), self.gfx.hint, inner, pal.text3);
        return;
    }
    const body: d2d.RectF = .{ .left = inner.left, .top = inner.top, .right = inner.right, .bottom = inner.bottom - info_h };
    paintInfo(self, p, .{ .left = inner.left, .top = body.bottom + 8, .right = inner.right, .bottom = inner.bottom });

    if (self.gfx.target_gen != pv.bmp_target) {
        // 渲染目标重建过：旧位图作废
        if (pv.bmp) |b| b.release();
        pv.bmp = null;
        pv.bmp_target = self.gfx.target_gen;
    }
    switch (pv.content) {
        .none => if (!pv.pending) p.text(L("没有预览"), self.gfx.hint, body, pal.text3),
        .failed => p.text(L("没有预览"), self.gfx.hint, body, pal.text3),
        .image => |im| paintImage(self, p, body, im.img, im.icon),
        .text => |t| paintText(self, p, body, t.chars, t.truncated),
    }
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
    p.rt.drawTextLayout(.{ .x = box.left, .y = box.top - pv.scroll }, layout, p.b());
    if (truncated) {
        const y = box.top - pv.scroll + pv.layout_h - 22;
        p.text(L("（只显示文件开头的一部分）"), self.gfx.text, .{ .left = box.left, .top = y, .right = box.right, .bottom = y + 20 }, pal.text3);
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
        put(&line, &n, L("文件夹"));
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
