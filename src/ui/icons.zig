//! 系统图标：后台 STA 线程取，按扩展名缓存，取到之前先画矢量占位。
//!
//! 资源管理器里慢的不是“画图标”，而是“取图标”：`SHGetFileInfo` 要查注册表、加载图标处理程序
//! （第三方 Shell 扩展）、可能读文件头，同步做会卡住 UI。这里的做法和 Explorer++、Open Salamander
//! 一样：UI 线程只查缓存，没有就排队交给一个后台线程，先画矢量图标，取到以后再重画。
//!
//! 缓存分两层：
//!   键（扩展名 / 文件路径 / 驱动器 / 普通文件夹）→ 系统图像列表里的序号
//!   序号 → 像素（以及按需在当前渲染目标上创建的 D2D 位图）
//! 大多数文件按扩展名共用一个键；只有 exe、lnk、ico 等图标随文件不同的类型才按文件取
//! （见 core.filetype.iconKey）。很多扩展名对应同一个序号（比如所有未知类型），像素只取一次。
//! 文件夹只有带“只读”或“系统”属性的才可能用 desktop.ini 自定义图标（Windows 的规定），
//! 只对这些文件夹按路径取，其余文件夹共用一个图标。
//!
//! 像素的取法：图像列表 → HICON → 分别画在黑底和白底的 32 位 DIB 上，
//! 两次结果的差就是透明度，黑底那张就是预乘过的颜色。这样不论图标是带 alpha 的 32 位图标
//! 还是老式的掩码图标都能得到正确的预乘 BGRA，直接交给 Direct2D。

const std = @import("std");
const core = @import("core");
const win32 = @import("../platform/win/win32.zig");
const d2d = @import("../platform/win/d2d.zig");
const com = @import("../platform/win/com.zig");
const shell = @import("../platform/win/shell.zig");
const overlays = @import("../platform/win/overlays.zig");

pub const WM_ICONS = win32.WM_APP + 6;

/// 缓存键的类别（键的第一个字节）。
pub const Kind = enum(u8) {
    /// 按扩展名：id 是小写扩展名（含点）
    ext = 'e',
    /// 按文件：id 是文件名，dir 是所在文件夹
    file = 'p',
    /// 普通文件夹（共用一个图标）
    folder = 'f',
    /// 驱动器：id 是 “C:”
    drive = 'v',
    /// Shell 解析名（例如“此电脑”的 ::{CLSID}），先解析成绝对 PIDL
    shell = 's',
    /// 缩略图（IShellItemImageFactory，只要缩略图、不要图标）：id 是文件名，dir 是所在文件夹
    thumb = 't',
    /// 第三方覆盖图标（platform/win/overlays.zig）：id 是文件名，dir 是所在文件夹；没有覆盖图就是“取不到”
    overlay = 'o',
};

pub const namespace = struct {
    const L = std.unicode.utf8ToUtf16LeStringLiteral;
    pub const this_pc = L("::{20D04FE0-3AEA-1069-A2D8-08002B30309D}");
    pub const recycle_bin = L("::{645FF040-5081-101B-9F08-00AA002F954E}");
    pub const network = L("::{F02C1A0D-BE21-4350-88B0-7367FC96EF3C}");
    pub const home = L("::{F874310E-B6B7-47DC-BC84-B9E6B38F5903}");
    pub const gallery = L("::{E88865EA-0E1C-4E20-9AA6-EDCD0212C87C}");
    pub const libraries = L("::{031E4825-7B94-4DC3-B131-E946B44C8DD5}");
};

pub const Ask = struct {
    kind: Kind,
    id: []const u16 = &.{},
    dir: []const u16 = &.{},
    /// 只对 .file 有意义：文件属性（取不到时用来推断）
    attrs: u32 = 0,
    /// 较旧系统没有某些 Shell 节点时使用的真实路径。
    fallback_path: []const u16 = &.{},
    /// 叠上快捷方式箭头（系统图像列表里的覆盖图，SHGetIconOverlayIndex(NULL, IDO_SHGIOI_LINK)）
    link: bool = false,
    /// 真实的文件 / 文件夹（所在文件夹 + 名字），用来问第三方覆盖图标；空 = 不问
    ov_dir: []const u16 = &.{},
    ov_name: []const u16 = &.{},
};

/// 序号表或像素表超过这个数就整体清空重来（每个像素图 16×16 时 1 KiB，32×32 时 4 KiB）。
const max_images = 4096;
const max_file_keys = 8192;
/// 慢的 Shell 扩展可能阻塞工作线程；滚动时不让排队的路径无限累积。
const max_pending = 256;
/// 缩略图像素的总预算：超过就丢掉全部缩略图，用到时再取（256 px 的缩略图每张 256 KiB）
const max_thumb_bytes = 192 * 1024 * 1024;
/// 缩略图没有系统图像列表序号：从这里开始编号，和图标序号分开
const thumb_base: i32 = 0x4000_0000;
/// 覆盖图单独画（不和图标合成）：系统图像列表序号加上这个，和图标（高位可能带快捷方式箭头）分开
const overlay_base: i32 = 0x2000_0000;
/// 同一扩展名连续这么多个文件都取不到缩略图（且从没取到过）就不再为它取
const thumb_give_up = 3;

pub const Request = struct {
    gen: u32,
    /// 缓存键（所有权交给结果）
    key: []u8,
    /// 交给 SHGetFileInfo 的路径
    path: [:0]u16,
    attrs: u32,
    use_attrs: bool,
    namespace: bool = false,
    fallback_path: ?[:0]u16 = null,
    px: u32,
    thumb: bool = false,
    ext_hash: u64 = 0,
    link: bool = false,
    overlay: bool = false,

    fn freePaths(r: Request, gpa: std.mem.Allocator) void {
        gpa.free(r.path);
        if (r.fallback_path) |p| gpa.free(p);
    }

    fn discard(r: Request, gpa: std.mem.Allocator) void {
        r.freePaths(gpa);
        gpa.free(r.key);
    }
};

pub const Image = struct {
    w: u32,
    h: u32,
    pixels: []u8,
};

pub const Result = struct {
    gen: u32,
    key: []u8,
    /// -1 表示取不到
    index: i32,
    /// 这个序号第一次取到时才带像素
    image: ?Image,
    thumb: bool = false,
    ext_hash: u64 = 0,
};

/// 两个线程共享的部分（锁保护）。UI 线程关闭时把所有权交给工作线程，由它释放。
const Shared = struct {
    gpa: std.mem.Allocator,
    hwnd: win32.HWND,
    lock: win32.SRWLOCK = .{},
    cv: win32.CONDITION_VARIABLE = .{},
    queue: std.ArrayList(Request) = .empty,
    done: std.ArrayList(Result) = .empty,
    quit: bool = false,
    /// 已经投递过 WM_ICONS 还没被处理：避免一次排队几百条消息
    posted: bool = false,
};

const Slot = union(enum) {
    pending,
    failed,
    index: i32,
};

const ThumbStat = struct { fails: u8 = 0, ok: bool = false };

const Img = struct {
    w: u32,
    h: u32,
    pixels: []u8,
    bmp: ?*d2d.Bitmap = null,
};

pub const Cache = struct {
    gpa: std.mem.Allocator,
    shared: ?*Shared = null,
    gen: u32 = 1,
    /// 画多大（DIP）：列表里 16，图标视图里 48 / 96 / 256
    dip: f32 = 16,
    /// 需要的图标像素尺寸（dip × 缩放比例）
    px: u32 = 16,
    thumb_bytes: usize = 0,
    /// 按扩展名记录缩略图取不取得到（键是小写扩展名的哈希）
    thumb_stats: std.AutoHashMapUnmanaged(u64, ThumbStat) = .empty,
    keys: std.StringHashMapUnmanaged(Slot) = .empty,
    images: std.AutoHashMapUnmanaged(i32, Img) = .empty,
    file_keys: u32 = 0,
    /// 位图所属的渲染目标“代”（渲染目标重建后旧位图不能再用）
    target_gen: u32 = 0,
    scratch: std.ArrayList(u8) = .empty,
    /// 登记了第三方覆盖图标处理程序：每个看得见的文件去问一遍（后台）；没有就完全不问
    overlays_on: bool = false,

    /// 启动工作线程。失败时不报错：只是一直画矢量图标。
    pub fn init(c: *Cache, gpa: std.mem.Allocator, hwnd: win32.HWND) void {
        c.* = .{ .gpa = gpa, .overlays_on = overlays.registeredCount() > 0 };
        const sh = gpa.create(Shared) catch return;
        sh.* = .{ .gpa = gpa, .hwnd = hwnd };
        const t = std.Thread.spawn(.{ .stack_size = 512 * 1024 }, work, .{sh}) catch {
            gpa.destroy(sh);
            return;
        };
        t.detach();
        c.shared = sh;
    }

    pub fn deinit(c: *Cache) void {
        if (c.shared) |sh| {
            // 工作线程可能正卡在一个慢的网络路径上：不等它，让它自己收尾并释放 Shared。
            win32.AcquireSRWLockExclusive(&sh.lock);
            sh.quit = true;
            win32.WakeAllConditionVariable(&sh.cv);
            win32.ReleaseSRWLockExclusive(&sh.lock);
            c.shared = null;
        }
        c.clear();
        c.keys.deinit(c.gpa);
        c.images.deinit(c.gpa);
        c.thumb_stats.deinit(c.gpa);
        c.scratch.deinit(c.gpa);
    }

    fn clear(c: *Cache) void {
        var it = c.keys.keyIterator();
        while (it.next()) |k| c.gpa.free(k.*);
        c.keys.clearRetainingCapacity();
        var ii = c.images.valueIterator();
        while (ii.next()) |img| {
            if (img.bmp) |b| b.release();
            c.gpa.free(img.pixels);
        }
        c.images.clearRetainingCapacity();
        c.file_keys = 0;
        c.thumb_bytes = 0;
        c.gen +%= 1;
        if (c.shared) |sh| {
            // 只让已开始的旧请求完成；结果仍由 collect 按代丢弃。
            win32.AcquireSRWLockExclusive(&sh.lock);
            var stale = sh.queue;
            sh.queue = .empty;
            win32.ReleaseSRWLockExclusive(&sh.lock);
            for (stale.items) |r| r.discard(c.gpa);
            stale.deinit(c.gpa);
        }
    }

    /// DPI 变了：图标尺寸跟着变，全部重取。
    pub fn setScale(c: *Cache, scale: f32) void {
        c.setSize(c.dip, scale);
    }

    /// 换图标大小（DIP）和缩放比例；像素尺寸变了就全部重取。
    pub fn setSize(c: *Cache, dip: f32, scale: f32) void {
        c.dip = dip;
        const px: u32 = @intFromFloat(@round(dip * scale));
        if (px == c.px) return;
        c.clear();
        c.px = px;
    }

    /// 这个文件名的扩展名值得取缩略图吗（同类文件接连取不到就不再试）。
    pub fn thumbWorth(c: *const Cache, name: []const u16) bool {
        const st = c.thumb_stats.get(extHash(name)) orelse return true;
        return st.ok or st.fails < thumb_give_up;
    }

    /// 在左上角 (x, top) 的 dip×dip 方框里画图标（缩略图保持比例、水平居中、底边对齐）；
    /// 还没有就排队去取并返回 false（调用方画占位）。
    pub fn draw(c: *Cache, rt: *d2d.HwndRenderTarget, target_gen: u32, scale: f32, ask: Ask, x: f32, top_: f32, opacity: f32) bool {
        return c.drawBox(rt, target_gen, scale, ask, x, top_, c.dip, opacity);
    }

    /// 同 draw，但画进 box×box 的方框（比缓存的尺寸小时等比缩小，不放大）：删除确认框里的图标用。
    pub fn drawBox(c: *Cache, rt: *d2d.HwndRenderTarget, target_gen: u32, scale: f32, ask: Ask, x: f32, top_: f32, box: f32, opacity: f32) bool {
        if (c.shared == null) return false;
        if (target_gen != c.target_gen) {
            c.releaseBitmaps();
            c.target_gen = target_gen;
        }
        const key = c.makeKey(ask) catch return false;
        const slot = c.keys.get(key) orelse {
            c.request(ask, key);
            return false;
        };
        const index = switch (slot) {
            .index => |i| i,
            else => return false,
        };
        const img = c.images.getPtr(index) orelse return false;
        if (img.bmp == null) {
            img.bmp = rt.createBitmap(.{ .width = img.w, .height = img.h }, img.pixels.ptr, img.w * 4, &.{
                .pixelFormat = .{ .format = d2d.DXGI_FORMAT_B8G8R8A8_UNORM, .alphaMode = d2d.ALPHA_MODE_PREMULTIPLIED },
            }) catch return false;
        }
        // 按像素原样大小画；放不下就等比缩小
        var w = @as(f32, @floatFromInt(img.w)) / scale;
        var h = @as(f32, @floatFromInt(img.h)) / scale;
        const fit = @min(1, @min(box / w, box / h));
        w *= fit;
        h *= fit;
        // 对齐到设备像素：图标像素和屏幕像素一一对应时最清楚
        const left = @round((x + (box - w) / 2) * scale) / scale;
        const top = @round((top_ + box - h) * scale) / scale;
        const exact = fit == 1 and @abs(w * scale - @as(f32, @floatFromInt(img.w))) < 0.01;
        rt.drawBitmap(img.bmp.?, .{ .left = left, .top = top, .right = left + w, .bottom = top + h }, opacity, if (exact) d2d.BITMAP_INTERPOLATION_MODE_NEAREST_NEIGHBOR else d2d.BITMAP_INTERPOLATION_MODE_LINEAR);
        return true;
    }

    /// 在图标（或缩略图）上叠第三方覆盖图；覆盖图和图标一样大，图案在角上。还没问到或没有就什么都不画。
    pub fn drawOverlay(c: *Cache, rt: *d2d.HwndRenderTarget, target_gen: u32, scale: f32, ask: Ask, x: f32, top: f32, opacity: f32) void {
        if (!c.overlays_on or ask.ov_name.len == 0) return;
        _ = c.draw(rt, target_gen, scale, .{ .kind = .overlay, .id = ask.ov_name, .dir = ask.ov_dir }, x, top, opacity);
    }

    fn releaseBitmaps(c: *Cache) void {
        var ii = c.images.valueIterator();
        while (ii.next()) |img| {
            if (img.bmp) |b| b.release();
            img.bmp = null;
        }
    }

    /// 键 = 类别字节 + UTF-16 内容（按文件时是“文件夹\文件名”）。放在 scratch 里，查表不分配。
    fn makeKey(c: *Cache, ask: Ask) ![]const u8 {
        c.scratch.clearRetainingCapacity();
        try c.scratch.append(c.gpa, @backingInt(ask.kind));
        if (ask.kind == .file or ask.kind == .thumb or ask.kind == .overlay) {
            try c.scratch.appendSlice(c.gpa, std.mem.sliceAsBytes(ask.dir));
            try c.scratch.appendSlice(c.gpa, std.mem.sliceAsBytes(&[_]u16{0}));
        }
        try c.scratch.appendSlice(c.gpa, std.mem.sliceAsBytes(ask.id));
        if (ask.kind == .shell and ask.fallback_path.len != 0) {
            try c.scratch.appendSlice(c.gpa, &.{ 0, 0 });
            try c.scratch.appendSlice(c.gpa, std.mem.sliceAsBytes(ask.fallback_path));
        }
        // 带箭头的和不带的分开缓存（UTF-16 内容里不会出现 0xFFFF）
        if (ask.link) try c.scratch.appendSlice(c.gpa, &.{ 0xFF, 0xFF });
        return c.scratch.items;
    }

    fn request(c: *Cache, ask: Ask, key: []const u8) void {
        const sh = c.shared orelse return;
        // 只有 UI 线程入队；解锁后工作线程只会减少队列长度。
        win32.AcquireSRWLockExclusive(&sh.lock);
        const full = sh.queue.items.len >= max_pending;
        win32.ReleaseSRWLockExclusive(&sh.lock);
        // 不缓存这个 miss；完成消息触发下一次重画时再试。
        if (full) return;
        const per_file = ask.kind == .file or ask.kind == .thumb or ask.kind == .overlay;
        if (per_file and c.file_keys >= max_file_keys) c.dropFileKeys();
        // 先把要分配的都分配好，失败时什么都不留下
        const map_key = c.gpa.dupe(u8, key) catch return;
        const req_key = c.gpa.dupe(u8, key) catch {
            c.gpa.free(map_key);
            return;
        };
        const path = requestPath(c.gpa, ask) catch {
            c.gpa.free(map_key);
            c.gpa.free(req_key);
            return;
        };
        c.keys.put(c.gpa, map_key, .pending) catch {
            c.gpa.free(map_key);
            c.gpa.free(req_key);
            c.gpa.free(path);
            return;
        };
        if (per_file) c.file_keys += 1;
        const fallback = if (ask.kind == .shell and ask.fallback_path.len != 0)
            c.gpa.dupeSentinel(u16, ask.fallback_path, 0) catch null
        else
            null;
        const req: Request = .{
            .gen = c.gen,
            .key = req_key,
            .path = path,
            .attrs = switch (ask.kind) {
                .ext => win32.FILE_ATTRIBUTE_NORMAL,
                .folder => win32.FILE_ATTRIBUTE_DIRECTORY,
                .file => ask.attrs,
                .drive, .shell, .thumb, .overlay => 0,
            },
            .use_attrs = ask.kind == .ext or ask.kind == .folder,
            .namespace = ask.kind == .shell,
            .fallback_path = fallback,
            .px = c.px,
            .thumb = ask.kind == .thumb,
            .ext_hash = if (ask.kind == .thumb) extHash(ask.id) else 0,
            .link = ask.link and ask.kind != .thumb and ask.kind != .overlay,
            .overlay = ask.kind == .overlay,
        };
        win32.AcquireSRWLockExclusive(&sh.lock);
        const ok = if (sh.queue.append(c.gpa, req)) true else |_| false;
        win32.ReleaseSRWLockExclusive(&sh.lock);
        if (ok) {
            win32.WakeConditionVariable(&sh.cv);
        } else {
            req.discard(c.gpa);
            c.keys.getPtr(key).?.* = .failed;
        }
    }

    /// 按文件的键太多了（比如翻过一个有几万个 exe 的文件夹）：丢掉它们，用到时再取。
    fn dropFileKeys(c: *Cache) void {
        var doomed: std.ArrayList([]const u8) = .empty;
        defer doomed.deinit(c.gpa);
        var it = c.keys.iterator();
        while (it.next()) |e| {
            const k = e.key_ptr.*[0];
            if ((k == @backingInt(Kind.file) or k == @backingInt(Kind.thumb) or k == @backingInt(Kind.overlay)) and e.value_ptr.* != .pending)
                doomed.append(c.gpa, e.key_ptr.*) catch break;
        }
        for (doomed.items) |k| {
            _ = c.keys.remove(k);
            c.gpa.free(k);
        }
        c.file_keys -|= @intCast(doomed.items.len);
    }

    /// 缩略图超出预算：全部丢掉（键和像素），用到时再取。
    fn dropThumbs(c: *Cache) void {
        var doomed: std.ArrayList([]const u8) = .empty;
        defer doomed.deinit(c.gpa);
        var it = c.keys.iterator();
        while (it.next()) |e| {
            if (e.key_ptr.*[0] == @backingInt(Kind.thumb) and e.value_ptr.* != .pending)
                doomed.append(c.gpa, e.key_ptr.*) catch break;
        }
        for (doomed.items) |k| {
            _ = c.keys.remove(k);
            c.gpa.free(k);
        }
        c.file_keys -|= @intCast(doomed.items.len);
        var idx: std.ArrayList(i32) = .empty;
        defer idx.deinit(c.gpa);
        var ii = c.images.iterator();
        while (ii.next()) |e| if (e.key_ptr.* >= thumb_base) idx.append(c.gpa, e.key_ptr.*) catch break;
        for (idx.items) |i| {
            const img = c.images.fetchRemove(i).?.value;
            if (img.bmp) |b| b.release();
            c.gpa.free(img.pixels);
        }
        c.thumb_bytes = 0;
    }

    /// 收取工作线程的结果（WM_ICONS）。返回是否有新图标（需要重画）。
    pub fn collect(c: *Cache) bool {
        const sh = c.shared orelse return false;
        win32.AcquireSRWLockExclusive(&sh.lock);
        var done = sh.done;
        sh.done = .empty;
        sh.posted = false;
        win32.ReleaseSRWLockExclusive(&sh.lock);
        defer done.deinit(c.gpa);

        var any = false;
        for (done.items) |r| {
            defer c.gpa.free(r.key);
            if (r.gen != c.gen) {
                if (r.image) |img| c.gpa.free(img.pixels);
                continue;
            }
            if (r.thumb) {
                const gop = c.thumb_stats.getOrPut(c.gpa, r.ext_hash) catch null;
                if (gop) |g| {
                    if (!g.found_existing) g.value_ptr.* = .{};
                    if (r.index >= 0) g.value_ptr.ok = true else g.value_ptr.fails +|= 1;
                }
                if (r.image) |img| {
                    if (c.thumb_bytes + img.pixels.len > max_thumb_bytes) c.dropThumbs();
                    c.thumb_bytes += img.pixels.len;
                }
            }
            if (r.image) |img| {
                if (c.images.count() >= max_images) {
                    // 极少见：清空后这批结果作废，下一帧重新排队
                    c.gpa.free(img.pixels);
                    c.clear();
                    any = true;
                    continue;
                }
                const gop = c.images.getOrPut(c.gpa, r.index) catch {
                    c.gpa.free(img.pixels);
                    continue;
                };
                if (gop.found_existing) {
                    if (gop.value_ptr.bmp) |b| b.release();
                    c.gpa.free(gop.value_ptr.pixels);
                }
                gop.value_ptr.* = .{ .w = img.w, .h = img.h, .pixels = img.pixels };
            }
            if (c.keys.getPtr(r.key)) |slot| {
                slot.* = if (r.index >= 0) .{ .index = r.index } else .failed;
                any = true;
            }
        }
        return any;
    }
};

/// 小写扩展名的哈希（没有扩展名时是空串的哈希）。
pub fn extHash(name: []const u16) u64 {
    var h = std.hash.Wyhash.init(0);
    const ext = core.entries.extension(name);
    for (ext) |ch| {
        const lc: u16 = if (ch >= 'A' and ch <= 'Z') ch + 32 else ch;
        h.update(std.mem.asBytes(&lc));
    }
    return h.final();
}

pub fn requestPath(gpa: std.mem.Allocator, ask: Ask) ![:0]u16 {
    const L = std.unicode.utf8ToUtf16LeStringLiteral;
    return switch (ask.kind) {
        // USEFILEATTRIBUTES 时文件不需要存在，只看名字
        .ext => std.mem.concatWithSentinel(gpa, u16, &.{ L("x"), ask.id }, 0),
        .folder => std.mem.concatWithSentinel(gpa, u16, &.{L("folder")}, 0),
        .drive => std.mem.concatWithSentinel(gpa, u16, &.{ ask.id, L("\\") }, 0),
        .shell => std.mem.concatWithSentinel(gpa, u16, &.{ask.id}, 0),
        .file, .thumb, .overlay => blk: {
            const sep: []const u16 = if (ask.dir.len > 0 and ask.dir[ask.dir.len - 1] == '\\') &.{} else L("\\");
            break :blk std.mem.concatWithSentinel(gpa, u16, &.{ ask.dir, sep, ask.id }, 0);
        },
    };
}

// ======================================================================== 工作线程

/// IImageList（commoncontrols.h）的槽位：GetIcon 10，GetIconSize 16，GetOverlayImage 31。
const ImageList = opaque {
    fn getIcon(self: *ImageList, i: i32, flags: u32) ?win32.HICON {
        var h: ?win32.HICON = null;
        const hr = com.call(fn (*ImageList, i32, u32, *?win32.HICON) callconv(.winapi) com.HRESULT, self, 10, .{ i, flags, &h });
        return if (hr < 0) null else h;
    }
    /// 覆盖序号（1…15）在图像列表里对应的图像序号（GetOverlayImage，槽位 31）。
    fn getOverlayImage(self: *ImageList, ov: i32) ?i32 {
        var i: i32 = -1;
        const hr = com.call(fn (*ImageList, i32, *i32) callconv(.winapi) com.HRESULT, self, 31, .{ ov, &i });
        return if (hr < 0 or i < 0) null else i;
    }
    fn getIconSize(self: *ImageList) ?[2]i32 {
        var cx: i32 = 0;
        var cy: i32 = 0;
        const hr = com.call(fn (*ImageList, *i32, *i32) callconv(.winapi) com.HRESULT, self, 16, .{ &cx, &cy });
        return if (hr < 0 or cx <= 0 or cy <= 0) null else .{ cx, cy };
    }
};

pub const Worker = struct {
    gpa: std.mem.Allocator,
    /// 按像素尺寸选中的系统图像列表
    list: ?*ImageList = null,
    list_px: u32 = 0,
    size: [2]i32 = .{ 0, 0 },
    /// 本代已经取过像素的序号
    have: std.AutoHashMapUnmanaged(i32, void) = .empty,
    have_gen: u32 = 0,
    dc: ?win32.HDC = null,
    dib: ?win32.HBITMAP = null,
    old: ?win32.HGDIOBJ = null,
    bits: ?[*]u8 = null,
    dib_size: [2]i32 = .{ 0, 0 },
    thumb_seq: u32 = 0,
    /// 快捷方式箭头的覆盖序号（从 1 起；0 = 还没取，-1 = 取不到）
    link_overlay: i32 = 0,
    /// 覆盖图标管理器（第一次问覆盖图时在本线程创建）
    ov_mgr: ?*overlays.Manager = null,
    ov_mgr_tried: bool = false,

    pub fn deinit(w: *Worker) void {
        w.dropDib();
        if (w.dc) |dc| _ = win32.DeleteDC(dc);
        if (w.list) |l| com.release(l);
        if (w.ov_mgr) |m| m.release();
        w.have.deinit(w.gpa);
    }

    fn dropDib(w: *Worker) void {
        if (w.dc) |dc| if (w.old) |o| {
            _ = win32.SelectObject(dc, o);
        };
        if (w.dib) |b| _ = win32.DeleteObject(@ptrCast(b));
        w.dib = null;
        w.old = null;
        w.bits = null;
    }

    /// 选图像列表：系统小图标够大就用它，否则用大图标（32）或超大图标（48）缩小。
    fn useSize(w: *Worker, px: u32) void {
        if (w.list != null and w.list_px == px) return;
        if (w.list) |l| com.release(l);
        w.list = null;
        w.list_px = px;
        const candidates = [_]i32{ win32.SHIL_SMALL, win32.SHIL_LARGE, win32.SHIL_EXTRALARGE, win32.SHIL_JUMBO };
        for (candidates) |which| {
            var out: ?*anyopaque = null;
            if (win32.SHGetImageList(which, &win32.IID_IImageList, &out) < 0) continue;
            const l: *ImageList = @ptrCast(out orelse continue);
            const sz = l.getIconSize() orelse {
                com.release(l);
                continue;
            };
            if (sz[0] >= px or which == win32.SHIL_JUMBO) {
                w.list = l;
                w.size = sz;
                return;
            }
            com.release(l);
        }
    }

    fn ensureDib(w: *Worker) bool {
        if (w.dc == null) w.dc = win32.CreateCompatibleDC(null);
        const dc = w.dc orelse return false;
        if (w.dib != null and w.dib_size[0] == w.size[0] and w.dib_size[1] == w.size[1]) return true;
        w.dropDib();
        const bmi: win32.BITMAPINFO = .{ .bmiHeader = .{ .biWidth = w.size[0], .biHeight = -w.size[1] } };
        var bits: ?*anyopaque = null;
        const dib = win32.CreateDIBSection(dc, &bmi, win32.DIB_RGB_COLORS, &bits, null, 0) orelse return false;
        w.dib = dib;
        w.bits = @ptrCast(bits orelse return false);
        w.old = win32.SelectObject(dc, @ptrCast(dib));
        w.dib_size = w.size;
        return true;
    }

    fn render(w: *Worker, hicon: win32.HICON, fill: u8) bool {
        const n: usize = @intCast(w.size[0] * w.size[1] * 4);
        @memset(w.bits.?[0..n], fill);
        if (!win32.DrawIconEx(w.dc.?, 0, 0, hicon, w.size[0], w.size[1], 0, null, win32.DI_NORMAL).toBool()) return false;
        _ = win32.GdiFlush();
        return true;
    }

    /// 取序号 `index` 的像素：黑底、白底各画一次，算出预乘 BGRA。`overlay` 不为 0 时
    /// 让图像列表把这个覆盖图叠上去（IImageList::GetIcon 的 flags 带 INDEXTOOVERLAYMASK(overlay)，
    /// 即 overlay << 8，commctrl.h）。
    fn pixels(w: *Worker, index: i32, overlay: i32) ?Image {
        const l = w.list orelse return null;
        const flags: u32 = win32.ILD_TRANSPARENT | (@as(u32, @intCast(overlay & 0xF)) << 8);
        const hicon = l.getIcon(index, flags) orelse return null;
        defer _ = win32.DestroyIcon(hicon);
        if (!w.ensureDib()) return null;
        const n: usize = @intCast(w.size[0] * w.size[1] * 4);
        const out = w.gpa.alloc(u8, n) catch return null;
        if (!w.render(hicon, 0)) {
            w.gpa.free(out);
            return null;
        }
        @memcpy(out, w.bits.?[0..n]);
        if (!w.render(hicon, 0xFF)) {
            w.gpa.free(out);
            return null;
        }
        const white = w.bits.?[0..n];
        var i: usize = 0;
        while (i < n) : (i += 4) {
            // 黑底：c·a；白底：c·a + 255·(1−a)。差 = 255·(1−a)
            const diff = @as(i32, white[i + 1]) - @as(i32, out[i + 1]);
            const a: u8 = @intCast(std.math.clamp(255 - diff, 0, 255));
            out[i + 0] = @min(out[i + 0], a);
            out[i + 1] = @min(out[i + 1], a);
            out[i + 2] = @min(out[i + 2], a);
            out[i + 3] = a;
        }
        return .{ .w = @intCast(w.size[0]), .h = @intCast(w.size[1]), .pixels = out };
    }

    /// 缩略图：IShellItemImageFactory 只要缩略图（没有缩略图处理程序的类型直接失败，调用方改画图标）。
    fn thumb(w: *Worker, req: Request) Result {
        var res: Result = .{ .gen = req.gen, .key = req.key, .index = -1, .image = null, .thumb = true, .ext_hash = req.ext_hash };
        const hbmp = shell.getImage(req.path.ptr, @intCast(req.px), shell.SIIGBF_THUMBNAILONLY) orelse return res;
        defer _ = win32.DeleteObject(@ptrCast(hbmp));
        res.image = w.bitmapPixels(hbmp) orelse return res;
        w.thumb_seq +%= 1;
        res.index = thumb_base + @as(i32, @intCast(w.thumb_seq & 0x3FFF_FFFF));
        return res;
    }

    fn bitmapPixels(w: *Worker, hbmp: win32.HBITMAP) ?Image {
        return hbitmapPixels(w.gpa, &w.dc, hbmp);
    }

    /// 快捷方式箭头的覆盖序号（1…15），取不到返回 0。
    fn linkOverlay(w: *Worker) i32 {
        if (w.link_overlay == 0) {
            const ov = win32.SHGetIconOverlayIndexW(null, win32.IDO_SHGIOI_LINK);
            w.link_overlay = if (ov >= 1 and ov <= 15) ov else -1;
        }
        return @max(w.link_overlay, 0);
    }

    /// 第三方覆盖图：问 Shell 这一项有没有覆盖序号，有就取那张覆盖图（单独的像素，画的时候叠上去）。
    /// 快捷方式箭头已经合成在图标里了，不再叠一次。
    fn thirdPartyOverlay(w: *Worker, req: Request) Result {
        var res: Result = .{ .gen = req.gen, .key = req.key, .index = -1, .image = null };
        if (req.gen != w.have_gen) {
            w.have.clearRetainingCapacity();
            w.have_gen = req.gen;
        }
        w.useSize(req.px);
        if (w.ov_mgr == null and !w.ov_mgr_tried) {
            w.ov_mgr_tried = true;
            w.ov_mgr = overlays.Manager.create();
        }
        const l = w.list orelse return res;
        const img = overlays.imageIndexOf(w.ov_mgr, req.path.ptr, w.linkOverlay(), l, ImageList.getOverlayImage) orelse return res;
        const index = overlay_base + img;
        res.index = index;
        const gop = w.have.getOrPut(w.gpa, index) catch return res;
        if (!gop.found_existing) {
            res.image = w.pixels(img, 0);
            if (res.image == null) {
                _ = w.have.remove(index);
                res.index = -1;
            }
        }
        return res;
    }

    pub fn handle(w: *Worker, req: Request) Result {
        defer req.freePaths(w.gpa);
        if (req.thumb) return w.thumb(req);
        if (req.overlay) return w.thirdPartyOverlay(req);
        var res: Result = .{ .gen = req.gen, .key = req.key, .index = -1, .image = null };
        if (req.gen != w.have_gen) {
            w.have.clearRetainingCapacity();
            w.have_gen = req.gen;
        }
        w.useSize(req.px);
        var info: win32.SHFILEINFOW = .{};
        var flags: u32 = win32.SHGFI_SYSICONINDEX | win32.SHGFI_SMALLICON;
        if (req.use_attrs) flags |= win32.SHGFI_USEFILEATTRIBUTES;
        if (req.namespace) {
            // 非文件系统对象必须传绝对 PIDL；把 ::{CLSID} 当文件路径会得到错误的图标或失败。
            if (!namespaceIcon(req.path.ptr, &info, flags)) {
                const fallback = req.fallback_path orelse return res;
                if (win32.SHGetFileInfoW(fallback.ptr, 0, &info, @sizeOf(win32.SHFILEINFOW), flags) == 0) return res;
            }
        } else if (win32.SHGetFileInfoW(req.path.ptr, req.attrs, &info, @sizeOf(win32.SHFILEINFOW), flags) == 0) return res;
        if (info.iIcon < 0 or info.iIcon >= 1 << 24) return res;
        // 带箭头的图：序号的高位放覆盖序号（1…15），和不带箭头的同一图标分开
        const ov: i32 = if (req.link) w.linkOverlay() else 0;
        const index = info.iIcon | (ov << 24);
        res.index = index;
        const gop = w.have.getOrPut(w.gpa, index) catch return res;
        if (!gop.found_existing) {
            res.image = w.pixels(info.iIcon, ov);
            if (res.image == null) {
                _ = w.have.remove(index);
                res.index = -1;
            }
        }
        return res;
    }
};

fn namespaceIcon(name: [*:0]const u16, info: *win32.SHFILEINFOW, flags: u32) bool {
    const SHGFI_PIDL: u32 = 0x8;
    var pidl: ?*shell.ITEMIDLIST = null;
    const hr = shell.SHParseDisplayName(name, null, &pidl, 0, null);
    defer win32.CoTaskMemFree(pidl);
    if (hr < 0) return false;
    const item = pidl orelse return false;
    // SHGFI_PIDL 改变第一个参数的含义；Shell 不会把它作为字符串读取。
    const param: [*:0]const u16 = @ptrFromInt(@intFromPtr(item));
    return win32.SHGetFileInfoW(param, 0, info, @sizeOf(win32.SHFILEINFOW), flags | SHGFI_PIDL) != 0;
}

test "Shell namespace resolves This PC and Recycle Bin icons" {
    const co = win32.CoInitializeEx(null, win32.COINIT_APARTMENTTHREADED | win32.COINIT_DISABLE_OLE1DDE);
    try std.testing.expect(co >= 0);
    defer win32.CoUninitialize();
    const L = std.unicode.utf8ToUtf16LeStringLiteral;
    const flags = win32.SHGFI_SYSICONINDEX | win32.SHGFI_SMALLICON;
    var pc: win32.SHFILEINFOW = .{};
    var bin: win32.SHFILEINFOW = .{};
    try std.testing.expect(namespaceIcon(L("::{20D04FE0-3AEA-1069-A2D8-08002B30309D}"), &pc, flags));
    try std.testing.expect(namespaceIcon(L("::{645FF040-5081-101B-9F08-00AA002F954E}"), &bin, flags));
    try std.testing.expect(pc.iIcon >= 0 and bin.iIcon >= 0 and pc.iIcon != bin.iIcon);
}

test "icon request queue is bounded and resets with the cache generation" {
    const gpa = std.testing.allocator;
    var sh: Shared = .{ .gpa = gpa, .hwnd = @ptrFromInt(1) };
    var cache: Cache = .{ .gpa = gpa, .shared = &sh };
    defer {
        cache.clear();
        cache.shared = null;
        cache.deinit();
    }
    for (0..max_pending + 1) |i| {
        const id = [1]u16{@intCast(i + 1)};
        const ask: Ask = .{ .kind = .ext, .id = &id };
        cache.request(ask, try cache.makeKey(ask));
    }
    try std.testing.expectEqual(@as(usize, max_pending), sh.queue.items.len);
    try std.testing.expectEqual(@as(u32, max_pending), cache.keys.count());
    const generation = cache.gen;
    cache.setSize(32, 1);
    try std.testing.expectEqual(generation + 1, cache.gen);
    try std.testing.expectEqual(@as(usize, 0), sh.queue.items.len);
    try std.testing.expectEqual(@as(u32, 0), cache.keys.count());

    const ask: Ask = .{ .kind = .folder };
    cache.request(ask, try cache.makeKey(ask));
    try std.testing.expectEqual(@as(usize, 1), sh.queue.items.len);
    try std.testing.expectEqual(cache.gen, sh.queue.items[0].gen);
}

fn work(sh: *Shared) void {
    // SHGetFileInfo 需要 COM；图标处理程序很多只支持单线程套间
    const co = win32.CoInitializeEx(null, win32.COINIT_APARTMENTTHREADED | win32.COINIT_DISABLE_OLE1DDE);
    defer if (co >= 0) win32.CoUninitialize();
    var w: Worker = .{ .gpa = sh.gpa };
    defer w.deinit();

    while (true) {
        win32.AcquireSRWLockExclusive(&sh.lock);
        while (sh.queue.items.len == 0 and !sh.quit) _ = win32.SleepConditionVariableSRW(&sh.cv, &sh.lock, win32.INFINITE, 0);
        if (sh.quit) {
            win32.ReleaseSRWLockExclusive(&sh.lock);
            break;
        }
        // 后进先出：最新的请求对应屏幕上正在显示的行（快速滚动时跳过的行排在后面）
        const req = sh.queue.pop().?;
        win32.ReleaseSRWLockExclusive(&sh.lock);

        const res = w.handle(req);

        win32.AcquireSRWLockExclusive(&sh.lock);
        const quit = sh.quit;
        const ok = !quit and if (sh.done.append(sh.gpa, res)) true else |_| false;
        const post = ok and !sh.posted;
        if (post) sh.posted = true;
        win32.ReleaseSRWLockExclusive(&sh.lock);
        if (!ok) {
            sh.gpa.free(res.key);
            if (res.image) |img| sh.gpa.free(img.pixels);
            if (quit) break;
            continue;
        }
        if (post) _ = win32.PostMessageW(sh.hwnd, WM_ICONS, 0, 0);
    }

    // UI 已经关闭：释放剩下的一切
    for (sh.queue.items) |r| r.discard(sh.gpa);
    sh.queue.deinit(sh.gpa);
    for (sh.done.items) |r| {
        sh.gpa.free(r.key);
        if (r.image) |img| sh.gpa.free(img.pixels);
    }
    sh.done.deinit(sh.gpa);
    sh.gpa.destroy(sh);
}

/// HBITMAP → 自上而下的预乘 BGRA。GetImage 给的 alpha 是不是预乘的文档没写，这里按内容判断：
/// 有颜色分量大于 alpha 的像素就一定不是预乘的，替它乘上；alpha 全为 0 说明根本没有 alpha，当作不透明。
pub fn hbitmapPixels(gpa: std.mem.Allocator, dc_cache: *?win32.HDC, hbmp: win32.HBITMAP) ?Image {
    var bm: win32.BITMAP = .{};
    if (win32.GetObjectW(@ptrCast(hbmp), @sizeOf(win32.BITMAP), &bm) == 0) return null;
    const bw = bm.bmWidth;
    const bh: i32 = @intCast(@abs(bm.bmHeight));
    if (bw <= 0 or bh <= 0 or bw > 4096 or bh > 4096) return null;
    if (dc_cache.* == null) dc_cache.* = win32.CreateCompatibleDC(null);
    const dc = dc_cache.* orelse return null;
    const n: usize = @intCast(bw * bh * 4);
    const out = gpa.alloc(u8, n) catch return null;
    var bmi: win32.BITMAPINFO = .{ .bmiHeader = .{ .biWidth = bw, .biHeight = -bh } };
    if (win32.GetDIBits(dc, hbmp, 0, @intCast(bh), out.ptr, &bmi, win32.DIB_RGB_COLORS) == 0) {
        gpa.free(out);
        return null;
    }
    var any_alpha = false;
    var straight = false;
    var i: usize = 0;
    while (i < n) : (i += 4) {
        const a = out[i + 3];
        if (a != 0) any_alpha = true;
        if (out[i] > a or out[i + 1] > a or out[i + 2] > a) straight = true;
    }
    i = 0;
    if (!any_alpha) {
        while (i < n) : (i += 4) out[i + 3] = 255;
    } else if (straight) {
        while (i < n) : (i += 4) {
            const a: u16 = out[i + 3];
            inline for (0..3) |k| out[i + k] = @intCast((@as(u16, out[i + k]) * a + 127) / 255);
        }
    }
    return .{ .w = @intCast(bw), .h = @intCast(bh), .pixels = out };
}
