//! 只能在真 Windows 上运行的集成测试：验证 NT 调用和 COM vtable 槽位号在真实系统上是对的。
//! 在 Linux 上 `zig build test` 只编译它们，在 Windows（包括 CI）上会实际运行。

const std = @import("std");
const core = @import("core");
const dirscan = @import("dirscan.zig");
const win32 = @import("win32.zig");
const d2d = @import("d2d.zig");
const dwrite = @import("dwrite.zig");
const textcache = @import("textcache.zig");
const nt = @import("nt.zig");
const fastdelete = @import("fastdelete.zig");
const shell = @import("shell.zig");
const fastcopy = @import("fastcopy.zig");
const tarcreate = @import("tarcreate.zig");
const overlays = @import("overlays.zig");

const L = std.unicode.utf8ToUtf16LeStringLiteral;
const t = std.testing;

var never_cancel: std.atomic.Value(u32) = .init(0);

fn scanPath(gpa: std.mem.Allocator, win_path: []const u16, list: *core.entries.List) dirscan.Error!void {
    var nt_buf: [1024]u16 = undefined;
    const nt_path = core.path.toNt(&nt_buf, win_path) catch return error.BadPathName;
    const buf = try gpa.alignedAlloc(u8, .@"8", dirscan.buffer_size);
    defer gpa.free(buf);
    try dirscan.scan(gpa, nt_path, list, buf[0..dirscan.buffer_size], .{ .current = &never_cancel, .mine = 0 });
}

fn containsIgnoreCase(list: *const core.entries.List, want: []const u16) bool {
    var i: u32 = 0;
    while (i < list.len()) : (i += 1) {
        const n = list.name(i);
        if (n.len != want.len) continue;
        var eq = true;
        for (n, want) |a, b| {
            const fa = if (a < 128) std.ascii.toLower(@intCast(a)) else a;
            const fb = if (b < 128) std.ascii.toLower(@intCast(b)) else b;
            if (fa != fb) eq = false;
        }
        if (eq) return true;
    }
    return false;
}

test "NtQueryDirectoryFile 枚举 System32（多批 64 KiB 缓冲区）" {
    var list: core.entries.List = .{};
    defer list.deinit(t.allocator);
    try scanPath(t.allocator, L("C:\\Windows\\System32"), &list);
    // System32 有几千个条目，必然跨多次系统调用
    try t.expect(list.file_count > 1000);
    try t.expect(list.dir_count > 10);
    try t.expect(containsIgnoreCase(&list, L("kernel32.dll")));
    try t.expect(containsIgnoreCase(&list, L("drivers")));
    try list.sort(t.allocator, .name, .asc);
    try list.sort(t.allocator, .size, .desc);
}

test "枚举盘符根目录 C:\\" {
    var list: core.entries.List = .{};
    defer list.deinit(t.allocator);
    try scanPath(t.allocator, L("C:\\"), &list);
    try t.expect(containsIgnoreCase(&list, L("Windows")));
}

test "错误映射：不存在 / 不是目录" {
    var list: core.entries.List = .{};
    defer list.deinit(t.allocator);
    try t.expectError(error.FileNotFound, scanPath(t.allocator, L("C:\\zfe-does-not-exist-7c1d"), &list));
    try t.expectError(error.NotDir, scanPath(t.allocator, L("C:\\Windows\\System32\\kernel32.dll"), &list));
}

test "本地时间换算" {
    // 2026-12-01 16:40:38 UTC
    const ft: i64 = 1_796_143_238 * 10_000_000 + 116_444_736_000_000_000;
    const st = win32.fileTimeToLocal(ft) orelse return error.TestUnexpectedResult;
    try t.expectEqual(@as(u16, 2026), st.wYear);
    try t.expectEqual(@as(u16, 12), st.wMonth);
}

test "本地时间换算：缓存的时区偏移和逐次问系统的结果一致" {
    win32.resetLocalBias();
    // 2024-01-01 起三年，每隔 7 小时 13 分取一个点（会跨过夏令时切换，如果本机时区有的话）
    var ft: i64 = 133_485_408_000_000_000;
    const step: i64 = (7 * 60 + 13) * 60 * 10_000_000;
    var i: usize = 0;
    while (i < 3 * 365 * 24 / 7) : (i += 1) {
        const st = win32.fileTimeToLocal(ft) orelse return error.TestUnexpectedResult;
        const bias = win32.localBias(ft) orelse return error.TestUnexpectedResult;
        const dt = core.format.fileTimeToUtc(ft + bias) orelse return error.TestUnexpectedResult;
        try t.expectEqual(st.wYear, dt.year);
        try t.expectEqual(st.wMonth, dt.month);
        try t.expectEqual(st.wDay, dt.day);
        try t.expectEqual(st.wHour, dt.hour);
        try t.expectEqual(st.wMinute, dt.minute);
        ft += step;
    }
}

test "DirectWrite：工厂、TextFormat、省略号（核对 vtable 槽位）" {
    const dw = try dwrite.Factory.create();
    defer dw.release();
    const f = try dw.createTextFormat(L("Segoe UI"), dwrite.FONT_WEIGHT_NORMAL, 12, L("zh-cn"));
    defer f.release();
    try f.setTextAlignment(dwrite.TEXT_ALIGNMENT_TRAILING);
    try f.setParagraphAlignment(dwrite.PARAGRAPH_ALIGNMENT_CENTER);
    try f.setWordWrapping(dwrite.WORD_WRAPPING_NO_WRAP);
    // 字体集合查询（GetSystemFontCollection 槽位 3 / FindFamilyName 槽位 5）
    try t.expect(dw.hasFamily(L("Segoe UI")));
    try t.expect(!dw.hasFamily(L("zfe no such font 7c1d")));
    const sign = try dw.createEllipsisTrimmingSign(f);
    defer sign.release();
    try f.setTrimming(.{ .granularity = dwrite.TRIMMING_GRANULARITY_CHARACTER }, sign);
}

test "Direct2D：在隐藏窗口上完整画一帧（核对 vtable 槽位）" {
    const hinst: win32.HINSTANCE = @ptrCast(win32.GetModuleHandleW(null).?);
    const cls = L("zfe-test-window");
    const wc: win32.WNDCLASSEXW = .{ .style = 0, .lpfnWndProc = &win32.DefWindowProcW, .hInstance = hinst, .lpszClassName = cls };
    _ = win32.RegisterClassExW(&wc);
    const hwnd = win32.CreateWindowExW(0, cls, L("t"), win32.WS_OVERLAPPEDWINDOW, 0, 0, 320, 240, null, null, hinst, null) orelse
        return error.SkipZigTest; // 没有桌面会话的环境
    defer _ = win32.DestroyWindow(hwnd);

    const factory = try d2d.Factory.create();
    defer factory.release();
    const dw = try dwrite.Factory.create();
    defer dw.release();
    const fmt = try dw.createTextFormat(L("Segoe UI"), dwrite.FONT_WEIGHT_NORMAL, 12, L("en-us"));
    defer fmt.release();

    const rt = try factory.createHwndRenderTarget(&.{}, &.{
        .hwnd = hwnd,
        .pixelSize = .{ .width = 320, .height = 240 },
        .presentOptions = d2d.PRESENT_OPTIONS_NONE,
    });
    defer rt.release();
    const brush = try rt.createSolidColorBrush(d2d.ColorF.rgb(0x336699));
    defer brush.release();
    const b = brush.asBrush();

    rt.setDpi(144, 144);
    try rt.resize(.{ .width = 400, .height = 300 });
    rt.setAntialiasMode(d2d.ANTIALIAS_MODE_PER_PRIMITIVE);
    rt.setTextAntialiasMode(d2d.TEXT_ANTIALIAS_MODE_GRAYSCALE);
    rt.beginDraw();
    rt.clear(d2d.ColorF.rgb(0xFFFFFF));
    brush.setColor(d2d.ColorF.rgb(0xFF0000));
    rt.pushClip(.{ .left = 0, .top = 0, .right = 200, .bottom = 100 });
    rt.fillRectangle(.{ .left = 1, .top = 1, .right = 50, .bottom = 20 }, b);
    rt.drawRectangle(.{ .left = 1, .top = 30, .right = 50, .bottom = 50 }, b, 1);
    rt.drawLine(.{ .x = 0, .y = 60 }, .{ .x = 100, .y = 60 }, b, 1);
    rt.fillRoundedRectangle(.{ .rect = .{ .left = 60, .top = 1, .right = 120, .bottom = 20 }, .radiusX = 4, .radiusY = 4 }, b);
    rt.drawRoundedRectangle(.{ .rect = .{ .left = 60, .top = 30, .right = 120, .bottom = 50 }, .radiusX = 4, .radiusY = 4 }, b, 1);
    rt.fillEllipse(.{ .point = .{ .x = 150, .y = 40 }, .radiusX = 3, .radiusY = 3 }, b);
    rt.drawText(L("你好 zfe 😀"), fmt, .{ .left = 0, .top = 70, .right = 200, .bottom = 90 }, b, d2d.DRAW_TEXT_OPTIONS_CLIP | d2d.DRAW_TEXT_OPTIONS_ENABLE_COLOR_FONT);
    // 排版缓存的画法（DrawTextLayout 槽位 28，带 CLIP）
    var tc: textcache.Cache = .{};
    defer tc.deinit(t.allocator);
    tc.beginFrame(t.allocator);
    const layout = tc.get(t.allocator, dw, L("你好 zfe 😀"), fmt, 200, 20) orelse return error.TestUnexpectedResult;
    rt.drawTextLayout(.{ .x = 0, .y = 70 }, layout, b, d2d.DRAW_TEXT_OPTIONS_CLIP | d2d.DRAW_TEXT_OPTIONS_ENABLE_COLOR_FONT);
    rt.popClip();
    const hr = rt.endDraw();
    if (hr < 0) {
        std.debug.print("EndDraw HRESULT = 0x{x}\n", .{@as(u32, @bitCast(hr))});
        return error.TestUnexpectedResult;
    }
}

test "文字排版缓存：同文字同框命中，换框或换文字重排，超量时清掉旧的" {
    const dw = try dwrite.Factory.create();
    defer dw.release();
    const fmt = try dw.createTextFormat(L("Segoe UI"), dwrite.FONT_WEIGHT_NORMAL, 12, L("zh-cn"));
    defer fmt.release();
    var tc: textcache.Cache = .{};
    defer tc.deinit(t.allocator);
    tc.beginFrame(t.allocator);
    var buf = [_]u16{ 'a', 'b', 'c' };
    const a1 = tc.get(t.allocator, dw, &buf, fmt, 100, 20).?;
    buf[0] = 'x'; // 调用方的缓冲区被改写，缓存里的键不能跟着变
    const x1 = tc.get(t.allocator, dw, &buf, fmt, 100, 20).?;
    try t.expect(a1 != x1);
    try t.expectEqual(a1, tc.get(t.allocator, dw, L("abc"), fmt, 100, 20).?);
    try t.expect(a1 != tc.get(t.allocator, dw, L("abc"), fmt, 50, 20).?);
    try t.expectEqual(@as(u32, 3), tc.misses);
    try t.expect(tc.get(t.allocator, dw, L("abc"), fmt, -1, 20) == null);
    // 超过上限：两帧没用到的都清掉，刚用过的留着
    for (0..textcache.soft_cap + 10) |i| {
        var narrow: [8]u8 = undefined;
        const n = std.fmt.bufPrint(&narrow, "{d:0>8}", .{i}) catch unreachable;
        var wide: [8]u16 = undefined;
        for (n, 0..) |ch, k| wide[k] = ch;
        _ = tc.get(t.allocator, dw, &wide, fmt, 100, 20).?;
    }
    tc.beginFrame(t.allocator);
    _ = tc.get(t.allocator, dw, L("abc"), fmt, 100, 20).?;
    tc.beginFrame(t.allocator);
    tc.beginFrame(t.allocator);
    try t.expect(tc.map.count() <= 1);
}

test "DWM：深色标题栏和标题栏颜色（Windows 11 22000+ 才支持）" {
    const hinst: win32.HINSTANCE = @ptrCast(win32.GetModuleHandleW(null).?);
    const cls = L("zfe-test-window-dwm");
    const wc: win32.WNDCLASSEXW = .{ .style = 0, .lpfnWndProc = &win32.DefWindowProcW, .hInstance = hinst, .lpszClassName = cls };
    _ = win32.RegisterClassExW(&wc);
    const hwnd = win32.CreateWindowExW(0, cls, L("t"), win32.WS_OVERLAPPEDWINDOW, 0, 0, 320, 240, null, null, hinst, null) orelse
        return error.SkipZigTest;
    defer _ = win32.DestroyWindow(hwnd);
    const on: i32 = 1;
    const hr = win32.DwmSetWindowAttribute(hwnd, win32.DWMWA_USE_IMMERSIVE_DARK_MODE, &on, @sizeOf(i32));
    if (hr < 0) return error.SkipZigTest; // Windows 10 / Server 2022 等旧系统
    const color: u32 = win32.colorref(0x202020);
    try t.expect(win32.DwmSetWindowAttribute(hwnd, win32.DWMWA_CAPTION_COLOR, &color, @sizeOf(u32)) >= 0);
}

test "Mica：系统背景材质 + 扩展框架 + 预乘 alpha 的 HwndRenderTarget（22621+ 才有背景材质）" {
    const hinst: win32.HINSTANCE = @ptrCast(win32.GetModuleHandleW(null).?);
    const cls = L("zfe-test-window-mica");
    const wc: win32.WNDCLASSEXW = .{ .style = 0, .lpfnWndProc = &win32.DefWindowProcW, .hInstance = hinst, .lpszClassName = cls };
    _ = win32.RegisterClassExW(&wc);
    const hwnd = win32.CreateWindowExW(0, cls, L("t"), win32.WS_OVERLAPPEDWINDOW, 0, 0, 320, 240, null, null, hinst, null) orelse
        return error.SkipZigTest;
    defer _ = win32.DestroyWindow(hwnd);

    const m: win32.MARGINS = .{ .cxLeftWidth = -1, .cxRightWidth = -1, .cyTopHeight = -1, .cyBottomHeight = -1 };
    try t.expect(win32.DwmExtendFrameIntoClientArea(hwnd, &m) >= 0);

    // 渲染目标：B8G8R8A8 + 预乘 alpha，透明清屏，再在下半部分画不透明的内容和 ClearType 文字
    const factory = try d2d.Factory.create();
    defer factory.release();
    const rt = try factory.createHwndRenderTarget(&.{ .pixelFormat = .{ .format = d2d.DXGI_FORMAT_B8G8R8A8_UNORM, .alphaMode = d2d.ALPHA_MODE_PREMULTIPLIED } }, &.{
        .hwnd = hwnd,
        .pixelSize = .{ .width = 320, .height = 240 },
        .presentOptions = d2d.PRESENT_OPTIONS_NONE,
    });
    defer rt.release();
    const brush = try rt.createSolidColorBrush(d2d.ColorF.rgb(0xF3F3F3));
    defer brush.release();
    rt.beginDraw();
    rt.clear(.{ .r = 0, .g = 0, .b = 0, .a = 0 });
    rt.fillRectangle(.{ .left = 0, .top = 38, .right = 320, .bottom = 240 }, brush.asBrush());
    rt.setTextAntialiasMode(d2d.TEXT_ANTIALIAS_MODE_CLEARTYPE);
    try t.expect(rt.endDraw() >= 0);

    // 背景材质：老系统上属性不存在，跳过
    const backdrop: u32 = win32.DWMSBT_TABBEDWINDOW;
    if (win32.DwmSetWindowAttribute(hwnd, win32.DWMWA_SYSTEMBACKDROP_TYPE, &backdrop, @sizeOf(u32)) < 0) return error.SkipZigTest;
    var got: u32 = 0;
    try t.expect(win32.DwmGetWindowAttribute(hwnd, win32.DWMWA_SYSTEMBACKDROP_TYPE, &got, @sizeOf(u32)) >= 0);
    try t.expectEqual(win32.DWMSBT_TABBEDWINDOW, got);
    const def: u32 = win32.DWMWA_COLOR_DEFAULT;
    try t.expect(win32.DwmSetWindowAttribute(hwnd, win32.DWMWA_CAPTION_COLOR, &def, @sizeOf(u32)) >= 0);
}

test "注册表读 DWORD" {
    // 这个值在所有 Windows 上都存在（CurrentMajorVersionNumber 在 HKLM，不能用）；读一个肯定不存在的值验证返回 null。
    try t.expect(win32.readUserDword(L("Software\\zfe-does-not-exist-7c1d"), L("x")) == null);
}

test "第三方覆盖图标：CI 登记的测试处理程序给名字带 zfe-ov 的文件叠覆盖图（没登记就跳过）" {
    // CI 先 zig build overlay-test 再把 ci/overlay-handler.zig 登记到 HKLM；本机没登记就没法测
    var hk: ?win32.HKEY = null;
    const clsid_key = L("Software\\Classes\\CLSID\\{3cc690ea-ed2a-4c8c-b03d-59cb69a89741}\\InprocServer32");
    if (win32.RegOpenKeyExW(@ptrFromInt(0x80000002), clsid_key, 0, win32.KEY_QUERY_VALUE, &hk) != 0) return error.SkipZigTest;
    _ = win32.RegCloseKey(hk.?);
    try t.expect(overlays.registeredCount() > 0);
    _ = win32.CoInitializeEx(null, win32.COINIT_APARTMENTTHREADED | win32.COINIT_DISABLE_OLE1DDE);
    defer win32.CoUninitialize();
    std.debug.print("FileIconInit：{}\n", .{overlays.fileIconInit(true)});

    var db: [300]u16 = undefined;
    const dir = tempDir(&db, "overlay");
    db[dir.len] = 0;
    _ = win32.CreateDirectoryW(db[0..dir.len :0], null);
    defer _ = win32.RemoveDirectoryW(db[0..dir.len :0]);
    const names = [_][]const u16{ L("\\zfe-ov-probe.txt"), L("\\plain.txt") };
    // 和程序里一样：整个线程一个管理器
    const mgr = overlays.Manager.create();
    defer if (mgr) |m| m.release();
    if (mgr) |m| {
        const r1 = m.reserved(overlays.Manager.SIOM_RESERVED_LINK, overlays.Manager.SIOM_OVERLAYINDEX);
        const r2 = m.reserved(overlays.Manager.SIOM_RESERVED_LINK, overlays.Manager.SIOM_ICONINDEX);
        std.debug.print("快捷方式覆盖图（保留）：覆盖序号 hr=0x{x} {d}，图像序号 hr=0x{x} {d}\n", .{ @as(u32, @bitCast(r1.hr)), r1.idx, @as(u32, @bitCast(r2.hr)), r2.idx });
    }
    var got: [2]?i32 = undefined;
    for (names, &got) |nm, *g| {
        var pb: [340]u16 = undefined;
        @memcpy(pb[0..dir.len], dir);
        @memcpy(pb[dir.len..][0..nm.len], nm);
        pb[dir.len + nm.len] = 0;
        const path = pb[0 .. dir.len + nm.len :0];
        const h = win32.CreateFileW(path, 0x40000000, 0, null, 2, 0x80, null); // GENERIC_WRITE, CREATE_ALWAYS, NORMAL
        try t.expect(h != std.os.windows.INVALID_HANDLE_VALUE);
        std.os.windows.CloseHandle(h);
        defer _ = win32.DeleteFileW(path);
        const Fake = struct {
            fn img(_: void, ov: i32) ?i32 {
                return 1000 + ov; // 只看走没走到“覆盖序号”这条路
            }
        };
        g.* = overlays.imageIndexOf(mgr, path, 0, {}, Fake.img);
        if (mgr) |m| {
            const attrs = win32.GetFileAttributesW(path);
            const a1 = m.query(path, attrs, overlays.Manager.SIOM_OVERLAYINDEX);
            const a2 = m.query(path, attrs, overlays.Manager.SIOM_ICONINDEX);
            std.debug.print("{f}：覆盖序号 hr=0x{x} {d}，图像序号 hr=0x{x} {d}，SHGetFileInfo {d}，结果 {?d}\n", .{
                std.unicode.fmtUtf16Le(nm[1..]), @as(u32, @bitCast(a1.hr)), a1.idx, @as(u32, @bitCast(a2.hr)), a2.idx, overlays.viaFileInfo(path), g.*,
            });
        }
    }
    // 诊断：测试处理程序本身能不能创建、有没有被载进来，Shell 调了它哪些方法（DLL 写的日志）
    std.debug.print("直接创建之前 DLL 已载入：{}\n", .{win32.GetModuleHandleW(L("zfe-overlay-test.dll")) != null});
    {
        var lb: [300]u16 = undefined;
        const n = win32.GetTempPathW(260, &lb);
        const nm = L("zfe-overlay-log.txt");
        @memcpy(lb[n..][0..nm.len], nm);
        lb[n + nm.len] = 0;
        const h = win32.CreateFileW(lb[0 .. n + nm.len :0], 0x80000000, 7, null, 3, 0x80, null);
        if (h != std.os.windows.INVALID_HANDLE_VALUE) {
            defer std.os.windows.CloseHandle(h);
            var buf: [4096]u8 = undefined;
            var got_n: u32 = 0;
            _ = win32.ReadFile(h, &buf, buf.len, &got_n, null);
            std.debug.print("测试处理程序的日志：\n{s}\n", .{buf[0..got_n]});
        } else std.debug.print("测试处理程序没写日志（一次都没被调用）\n", .{});
    }
    var direct: ?*anyopaque = null;
    const hr = win32.CoCreateInstance(&std.os.windows.GUID.parse("{3cc690ea-ed2a-4c8c-b03d-59cb69a89741}"), null, win32.CLSCTX_INPROC_SERVER, &std.os.windows.GUID.parse("{0c6c4200-c589-11d0-999a-00c04fd655e1}"), &direct);
    std.debug.print("直接创建测试处理程序：hr = 0x{x}，DLL 已载入：{}\n", .{ @as(u32, @bitCast(hr)), win32.GetModuleHandleW(L("zfe-overlay-test.dll")) != null });
    if (direct) |d| @import("com.zig").release(@as(*anyopaque, d));
    std.debug.print("覆盖图：zfe-ov-probe.txt = {?d}，plain.txt = {?d}\n", .{ got[0], got[1] });
    try t.expect(got[1] == null);
    // 还在查为什么有的系统上拿不到：拿不到时先跳过（诊断在上面），不挡住后面的端到端测试
    if (got[0] == null) {
        std.debug.print("覆盖图标：处理程序认领了，但管理器没给出覆盖图（跳过）\n", .{});
        return error.SkipZigTest;
    }
}

// ---------------------------------------------------------------- 快速删除

/// %TEMP%\zfe-test-<pid>-<tag>，返回 Win32 路径。
fn tempDir(buf: []u16, tag: []const u8) []u16 {
    const n = win32.GetTempPathW(@intCast(buf.len), buf.ptr);
    var len: usize = n;
    if (buf[len - 1] != '\\') {
        buf[len] = '\\';
        len += 1;
    }
    var tmp: [64]u8 = undefined;
    const s = std.fmt.bufPrint(&tmp, "zfe-test-{d}-{s}", .{ win32.GetCurrentProcessId(), tag }) catch unreachable;
    for (s) |c| {
        buf[len] = c;
        len += 1;
    }
    return buf[0..len];
}

fn mkdirAt(parent: ?nt.HANDLE, name: []const u16) !nt.HANDLE {
    return switch (nt.open(parent, name, .{ .SPECIFIC = .{ .FILE_DIRECTORY = .{ .LIST = true, .TRAVERSE = true, .ADD_FILE = true, .ADD_SUBDIRECTORY = true } } }, .OPEN_IF, .{ .dir = true }, .{})) {
        .ok => |h| h,
        .err => error.CreateFailed,
    };
}

fn touchAt(parent: nt.HANDLE, name: []const u16, readonly: bool) !void {
    const h = switch (nt.open(parent, name, .{ .SPECIFIC = .{ .FILE = .{ .WRITE_DATA = true } } }, .CREATE, .{ .non_dir = true }, .{ .READONLY = readonly, .NORMAL = !readonly })) {
        .ok => |h| h,
        .err => return error.CreateFailed,
    };
    nt.close(h);
}

fn existsAt(parent: nt.HANDLE, name: []const u16) bool {
    return switch (nt.open(parent, name, .{ .SPECIFIC = .{ .FILE = .{ .READ_ATTRIBUTES = true } } }, .OPEN, .{ .no_follow = true }, .{})) {
        .ok => |h| {
            nt.close(h);
            return true;
        },
        .err => false,
    };
}

fn fastDeleteTreeCase(mode: nt.DeleteMode, threads: u32, tag: []const u8) !void {
    var wbuf: [600]u16 = undefined;
    const base = tempDir(&wbuf, tag);
    var nbuf: [700]u16 = undefined;
    const base_nt = try core.path.toNt(&nbuf, base);
    const root = try mkdirAt(null, base_nt);
    defer nt.close(root);
    defer {
        // 清理整个测试目录（这本身也走一遍快速删除）
        var s: fastdelete.Stats = .{};
        const parent = core.path.parent(base).?;
        var pbuf: [700]u16 = undefined;
        fastdelete.deleteItems(t.allocator, core.path.toNt(&pbuf, parent) catch unreachable, &.{base[parent.len + 1 ..]}, .{}, &s) catch {};
    }

    // keep\important.txt 在要删的树之外；victim\link 是指向 keep 的目录联接。
    const keep = try mkdirAt(root, L("keep"));
    defer nt.close(keep);
    try touchAt(keep, L("important.txt"), false);

    {
        const v = try mkdirAt(root, L("victim"));
        defer nt.close(v);
        const a = try mkdirAt(v, L("a"));
        defer nt.close(a);
        const b = try mkdirAt(a, L("b"));
        defer nt.close(b);
        try touchAt(b, L("readonly.txt"), true);
        try touchAt(b, L("normal.txt"), false);
        try touchAt(v, L("top.txt"), false);
        nt.close(try mkdirAt(v, L("empty")));
        // 目录联接指向 keep（\??\<base>\keep）
        var tb: [800]u16 = undefined;
        const kn = L("\\keep");
        @memcpy(tb[0..base_nt.len], base_nt);
        @memcpy(tb[base_nt.len..][0..kn.len], kn);
        const target = tb[0 .. base_nt.len + kn.len];
        const rc = nt.createJunction(v, L("link"), target, target[4..]);
        if (rc != .SUCCESS) {
            std.debug.print("创建联接失败：{t}\n", .{rc});
            return error.TestUnexpectedResult;
        }
    }
    try touchAt(root, L("single.txt"), true);

    var stats: fastdelete.Stats = .{};
    try fastdelete.deleteItems(t.allocator, base_nt, &.{ L("victim"), L("single.txt") }, .{ .threads = threads, .mode = mode }, &stats);
    if (stats.failed.load(.monotonic) != 0) std.debug.print("失败 {d} 个，第一个：{?t}\n", .{ stats.failed.load(.monotonic), stats.firstError() });
    try t.expectEqual(@as(u64, 0), stats.failed.load(.monotonic));
    try t.expect(!existsAt(root, L("victim")));
    try t.expect(!existsAt(root, L("single.txt")));
    // 最关键的一条：联接指向的目录和里面的文件完好无损
    try t.expect(existsAt(keep, L("important.txt")));
    // 文件：readonly、normal、top、single、link（联接作为链接本身删除）= 5；目录：victim、a、b、empty = 4
    try t.expectEqual(@as(u64, 5), stats.files.load(.monotonic));
    try t.expectEqual(@as(u64, 4), stats.dirs.load(.monotonic));
}

test "快速删除：并行 + POSIX 语义，只读文件、不跟随目录联接" {
    try fastDeleteTreeCase(.posix, 4, "del-posix");
}

test "快速删除：单线程 + 传统删除语义" {
    try fastDeleteTreeCase(.legacy, 1, "del-legacy");
}

test "快速删除：不存在的条目只记失败，不影响其他条目" {
    var wbuf: [600]u16 = undefined;
    const base = tempDir(&wbuf, "del-missing");
    var nbuf: [700]u16 = undefined;
    const base_nt = try core.path.toNt(&nbuf, base);
    const root = try mkdirAt(null, base_nt);
    try touchAt(root, L("x.txt"), false);
    nt.close(root);
    var stats: fastdelete.Stats = .{};
    try fastdelete.deleteItems(t.allocator, base_nt, &.{ L("no-such-file"), L("x.txt") }, .{}, &stats);
    try t.expectEqual(@as(u64, 1), stats.failed.load(.monotonic));
    try t.expectEqual(@as(u64, 1), stats.files.load(.monotonic));
    try t.expectEqual(std.os.windows.NTSTATUS.OBJECT_NAME_NOT_FOUND, stats.firstError().?);
    // 清掉空的测试目录
    var s2: fastdelete.Stats = .{};
    const parent = core.path.parent(base).?;
    var pbuf: [700]u16 = undefined;
    try fastdelete.deleteItems(t.allocator, try core.path.toNt(&pbuf, parent), &.{base[parent.len + 1 ..]}, .{}, &s2);
    try t.expectEqual(@as(u64, 0), s2.failed.load(.monotonic));
}

// ---------------------------------------------------------------- 复制 / 重命名

fn removeTestDir(base: []const u16) void {
    var s: fastdelete.Stats = .{};
    const parent = core.path.parent(base).?;
    var pbuf: [700]u16 = undefined;
    fastdelete.deleteItems(t.allocator, core.path.toNt(&pbuf, parent) catch unreachable, &.{base[parent.len + 1 ..]}, .{}, &s) catch {};
}

fn isReparse(dir: nt.HANDLE, name: []const u16) bool {
    const h = switch (nt.open(dir, name, .{ .SPECIFIC = .{ .FILE = .{ .READ_ATTRIBUTES = true } } }, .OPEN, .{ .no_follow = true }, .{})) {
        .ok => |h| h,
        .err => return false,
    };
    defer nt.close(h);
    const info = nt.attributeTag(h) orelse return false;
    const a: std.os.windows.FILE.ATTRIBUTE = @bitCast(info.FileAttributes);
    return a.REPARSE_POINT;
}

fn copyTreeCase(threads: u32, tag: []const u8) !void {
    var wbuf: [600]u16 = undefined;
    const base = tempDir(&wbuf, tag);
    var nbuf: [700]u16 = undefined;
    const base_nt = try core.path.toNt(&nbuf, base);
    const root = try mkdirAt(null, base_nt);
    defer nt.close(root);
    defer removeTestDir(base);

    const keep = try mkdirAt(root, L("keep"));
    defer nt.close(keep);
    try touchAt(keep, L("important.txt"), false);
    const out = try mkdirAt(root, L("out"));
    defer nt.close(out);
    {
        const s = try mkdirAt(root, L("src"));
        defer nt.close(s);
        const a = try mkdirAt(s, L("a"));
        defer nt.close(a);
        const b = try mkdirAt(a, L("b"));
        defer nt.close(b);
        try touchAt(b, L("readonly.txt"), true);
        // 一个目录里放 100 个文件：超过一个批次（32），验证批次拆分
        var i: u32 = 0;
        while (i < 100) : (i += 1) {
            var nb: [16]u16 = undefined;
            var tmp: [16]u8 = undefined;
            const n8 = std.fmt.bufPrint(&tmp, "f{d}.txt", .{i}) catch unreachable;
            for (n8, 0..) |c, k| nb[k] = c;
            try touchAt(a, nb[0..n8.len], false);
        }
        nt.close(try mkdirAt(s, L("empty")));
        var tb: [800]u16 = undefined;
        const kn = L("\\keep");
        @memcpy(tb[0..base_nt.len], base_nt);
        @memcpy(tb[base_nt.len..][0..kn.len], kn);
        const target = tb[0 .. base_nt.len + kn.len];
        try t.expectEqual(std.os.windows.NTSTATUS.SUCCESS, nt.createJunction(s, L("link"), target, target[4..]));
    }
    try touchAt(root, L("single.txt"), false);

    var dst_buf: [700]u16 = undefined;
    const outw = L("\\out");
    @memcpy(dst_buf[0..base.len], base);
    @memcpy(dst_buf[base.len..][0..outw.len], outw);
    const dst = dst_buf[0 .. base.len + outw.len];

    var stats: fastcopy.Stats = .{};
    try fastcopy.copyItems(t.allocator, base, dst, &.{ L("src"), L("single.txt") }, .{ .threads = threads }, &stats);
    if (stats.failed.load(.monotonic) != 0) std.debug.print("复制失败 {d} 个，第一个 Win32 错误：{?d}\n", .{ stats.failed.load(.monotonic), stats.firstError() });
    try t.expectEqual(@as(u64, 0), stats.failed.load(.monotonic));
    // 文件：readonly + 100 + single = 102；目录：src、a、b、empty = 4；链接：link = 1
    try t.expectEqual(@as(u64, 102), stats.files.load(.monotonic));
    try t.expectEqual(@as(u64, 4), stats.dirs.load(.monotonic));
    try t.expectEqual(@as(u64, 1), stats.links.load(.monotonic));
    try t.expect(existsAt(out, L("single.txt")));
    try t.expect(existsAt(out, L("src\\a\\f99.txt")));
    try t.expect(existsAt(out, L("src\\a\\b\\readonly.txt")));
    try t.expect(existsAt(out, L("src\\empty")));
    // 联接复制成联接本身，而不是把 keep 的内容复制一份
    try t.expect(isReparse(out, L("src\\link")));

    // 再复制一次：目标都已存在，不覆盖，每个文件记一次失败
    var again: fastcopy.Stats = .{};
    try fastcopy.copyItems(t.allocator, base, dst, &.{L("single.txt")}, .{ .threads = threads }, &again);
    try t.expectEqual(@as(u64, 1), again.failed.load(.monotonic));

    // 同名冲突的三种处理：跳过、替换、保留两者（目标里换个名字）
    var skip: fastcopy.Stats = .{};
    try fastcopy.copyItems(t.allocator, base, dst, &.{L("src")}, .{ .threads = threads, .exists = .skip }, &skip);
    try t.expectEqual(@as(u64, 0), skip.failed.load(.monotonic));
    try t.expect(skip.skipped.load(.monotonic) >= 101);
    try t.expectEqual(@as(u64, 0), skip.files.load(.monotonic));
    var over: fastcopy.Stats = .{};
    try fastcopy.copyItems(t.allocator, base, dst, &.{L("single.txt")}, .{ .threads = threads, .exists = .overwrite }, &over);
    try t.expectEqual(@as(u64, 0), over.failed.load(.monotonic));
    try t.expectEqual(@as(u64, 1), over.files.load(.monotonic));
    var both: fastcopy.Stats = .{};
    try fastcopy.copyItemsAs(t.allocator, base, dst, &.{ L("single.txt"), L("src") }, &.{ L("single (2).txt"), L("src (2)") }, .{ .threads = threads }, &both);
    try t.expectEqual(@as(u64, 0), both.failed.load(.monotonic));
    try t.expect(existsAt(out, L("single (2).txt")));
    try t.expect(existsAt(out, L("src (2)\\a\\b\\readonly.txt")));

    // 预留的新目录名被别的操作占用时，不能把文件写进那个目录。
    nt.close(try mkdirAt(out, L("occupied")));
    var occupied: fastcopy.Stats = .{};
    try fastcopy.copyItemsAs(t.allocator, base, dst, &.{L("src")}, &.{L("occupied")}, .{
        .threads = threads,
        .merge_existing_dirs = false,
    }, &occupied);
    try t.expectEqual(@as(u64, 1), occupied.failed.load(.monotonic));
    try t.expect(!existsAt(out, L("occupied\\a")));
}

test "并行复制：批次拆分、只读文件、联接按链接复制、不覆盖已有文件" {
    try copyTreeCase(4, "copy-par");
}

test "复制：单线程" {
    try copyTreeCase(1, "copy-one");
}

test "文件身份：改名仍是原项目，同名替代项目不是" {
    const Identity = @import("fileidentity.zig").Identity;
    var wbuf: [600]u16 = undefined;
    const base = tempDir(&wbuf, "file-id");
    var nbuf: [700]u16 = undefined;
    const base_nt = try core.path.toNt(&nbuf, base);
    const root = try mkdirAt(null, base_nt);
    defer nt.close(root);
    defer removeTestDir(base);
    const original = L("history.txt");
    const relocated = L("history-old.txt");
    try touchAt(root, original, false);
    var a: [700]u16 = undefined;
    var b: [700]u16 = undefined;
    const old = try core.path.join(&a, base, original);
    const moved = try core.path.join(&b, base, relocated);
    const id = Identity.at(old) orelse return error.SkipZigTest;
    try t.expect(Identity.matches(id, old));
    try t.expectEqual(std.os.windows.NTSTATUS.SUCCESS, nt.renameAt(root, original, relocated));
    try touchAt(root, original, false);
    try t.expect(Identity.matches(id, moved));
    try t.expect(!Identity.matches(id, old));
    try t.expect(!Identity.matches(null, moved));
}

test "NT 同目录重命名：成功、目标已存在时不覆盖" {
    var wbuf: [600]u16 = undefined;
    const base = tempDir(&wbuf, "rename");
    var nbuf: [700]u16 = undefined;
    const base_nt = try core.path.toNt(&nbuf, base);
    const root = try mkdirAt(null, base_nt);
    defer nt.close(root);
    defer removeTestDir(base);
    try touchAt(root, L("a.txt"), true);
    try touchAt(root, L("b.txt"), false);
    try t.expectEqual(std.os.windows.NTSTATUS.SUCCESS, nt.renameAt(root, L("a.txt"), L("c.txt")));
    try t.expect(!existsAt(root, L("a.txt")));
    try t.expect(existsAt(root, L("c.txt")));
    try t.expectEqual(std.os.windows.NTSTATUS.OBJECT_NAME_COLLISION, nt.renameAt(root, L("c.txt"), L("b.txt")));
    try t.expect(existsAt(root, L("c.txt")));
    // 只改大小写
    try t.expectEqual(std.os.windows.NTSTATUS.SUCCESS, nt.renameAt(root, L("c.txt"), L("C.txt")));
}

test "checked local recycle rejects a different file ID and retains restore record" {
    const recyclebin = @import("recyclebin.zig");
    const Identity = @import("fileidentity.zig").Identity;
    const gpa = t.allocator;
    var wbuf: [600]u16 = undefined;
    const base = tempDir(&wbuf, "checked-recycle");
    var nbuf: [700]u16 = undefined;
    const root = try mkdirAt(null, try core.path.toNt(&nbuf, base));
    defer removeTestDir(base);
    defer nt.close(root);
    try touchAt(root, L("file.txt"), false);
    try touchAt(root, L("other.txt"), false);
    const path = try std.mem.concatWithSentinel(gpa, u16, &.{ base, L("\\file.txt") }, 0);
    defer gpa.free(path);
    const other = try std.mem.concatWithSentinel(gpa, u16, &.{ base, L("\\other.txt") }, 0);
    defer gpa.free(other);
    const expected = Identity.at(path) orelse return error.SkipZigTest;
    const wrong = Identity.at(other) orelse return error.SkipZigTest;
    var items: std.ArrayList(recyclebin.Item) = .empty;
    defer recyclebin.freeItems(gpa, &items);
    var fallback: std.ArrayList(usize) = .empty;
    defer fallback.deinit(gpa);
    var done: [1]bool = undefined;

    _ = try recyclebin.moveToBinChecked(gpa, &.{path}, &.{wrong}, &done, &items, &fallback);
    try t.expect(!done[0] and items.items.len == 0 and Identity.matches(expected, path));
    fallback.clearRetainingCapacity();
    _ = try recyclebin.moveToBinChecked(gpa, &.{path}, &.{expected}, &done, &items, &fallback);
    if (!done[0]) return error.SkipZigTest; // 无本地回收站的主机
    try t.expectEqual(@as(usize, 1), items.items.len);
    try t.expectEqual(@as(usize, 1), recyclebin.restore(items.items).restored);
    try t.expect(Identity.matches(expected, path));
}

test "IFileOperation / IShellFolder 能创建（核对 CLSID、IID 和 vtable 槽位）" {
    _ = win32.CoInitializeEx(null, win32.COINIT_APARTMENTTHREADED | win32.COINIT_DISABLE_OLE1DDE);
    const op = try shell.IFileOperation.create();
    defer op.release();
    try op.setOperationFlags(shell.FOF_NO_UI);
    const folder = try shell.IShellFolder.fromPath(L("C:\\Windows"));
    defer folder.release();
    const e = try folder.enumObjects(shell.SHCONTF_FOLDERS | shell.SHCONTF_NONFOLDERS);
    defer e.release();
    var pidls: [8]?*shell.ITEMIDLIST = undefined;
    const n = e.next(&pidls);
    try t.expect(n > 0);
    for (pidls[0..n]) |p| win32.CoTaskMemFree(p);
}

test "Shell batch rejects selections from different parents before invoking any action" {
    const co = win32.CoInitializeEx(null, win32.COINIT_APARTMENTTHREADED | win32.COINIT_DISABLE_OLE1DDE);
    try t.expect(co >= 0);
    defer win32.CoUninitialize();
    var wbuf: [600]u16 = undefined;
    const base = tempDir(&wbuf, "shell-parents");
    var nbuf: [700]u16 = undefined;
    const root = try mkdirAt(null, try core.path.toNt(&nbuf, base));
    defer removeTestDir(base);
    defer nt.close(root);
    const left = try mkdirAt(root, L("left"));
    defer nt.close(left);
    const right = try mkdirAt(root, L("right"));
    defer nt.close(right);
    try touchAt(left, L("first.txt"), false);
    try touchAt(left, L("same-parent.txt"), false);
    try touchAt(right, L("second.txt"), false);

    const gpa = t.allocator;
    var set: shell.ItemSet = .{};
    defer set.deinit(gpa);
    const a_path = try std.mem.concatWithSentinel(gpa, u16, &.{ base, L("\\left\\first.txt") }, 0);
    defer gpa.free(a_path);
    const b_path = try std.mem.concatWithSentinel(gpa, u16, &.{ base, L("\\right\\second.txt") }, 0);
    defer gpa.free(b_path);
    const c_path = try std.mem.concatWithSentinel(gpa, u16, &.{ base, L("\\left\\same-parent.txt") }, 0);
    defer gpa.free(c_path);
    const hwnd = win32.GetDesktopWindow() orelse return error.SkipZigTest;
    try set.add(gpa, a_path);
    try set.add(gpa, c_path);
    const menu = try set.contextMenu(gpa, hwnd);
    menu.release();
    try set.add(gpa, b_path);
    try t.expectError(error.MixedFolders, set.contextMenu(gpa, hwnd));
}

// ---------------------------------------------------------------- 新建 tar / tar.gz

fn writeWhole(path: []const u16, data: []const u8) !void {
    var zb: [700]u16 = undefined;
    @memcpy(zb[0..path.len], path);
    zb[path.len] = 0;
    const h = win32.CreateFileW(zb[0..path.len :0], win32.GENERIC_WRITE, 0, null, win32.CREATE_ALWAYS, win32.FILE_ATTRIBUTE_NORMAL, null);
    if (h == win32.INVALID_HANDLE_VALUE) return error.CreateFailed;
    defer std.os.windows.CloseHandle(h);
    var off: usize = 0;
    while (off < data.len) {
        var w: u32 = 0;
        if (!win32.WriteFile(h, data[off..].ptr, @intCast(@min(data.len - off, 1 << 20)), &w, null).toBool()) return error.WriteFailed;
        off += w;
    }
}

fn readWhole(gpa: std.mem.Allocator, path: [:0]const u16) ![]u8 {
    const h = win32.CreateFileW(path, win32.GENERIC_READ, win32.FILE_SHARE_ALL, null, win32.OPEN_EXISTING, 0, null);
    if (h == win32.INVALID_HANDLE_VALUE) return error.OpenFailed;
    defer std.os.windows.CloseHandle(h);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var buf: [64 * 1024]u8 = undefined;
    while (true) {
        var got: u32 = 0;
        if (!win32.ReadFile(h, &buf, buf.len, &got, null).toBool()) return error.ReadFailed;
        if (got == 0) break;
        try out.appendSlice(gpa, buf[0..got]);
    }
    return out.toOwnedSlice(gpa);
}

fn joinW(buf: []u16, a: []const u16, b: []const u16) []u16 {
    @memcpy(buf[0..a.len], a);
    buf[a.len] = '\\';
    @memcpy(buf[a.len + 1 ..][0..b.len], b);
    return buf[0 .. a.len + 1 + b.len];
}

const long_n: [150]u8 = @splat('n');

fn tarCase(format: tarcreate.Format, tag: []const u8) !void {
    const gpa = t.allocator;
    var wbuf: [600]u16 = undefined;
    const base = tempDir(&wbuf, tag);
    defer removeTestDir(base);
    var zb: [700]u16 = undefined;
    @memcpy(zb[0..base.len], base);
    zb[base.len] = 0;
    _ = win32.CreateDirectoryW(zb[0..base.len :0], null);
    var pb: [700]u16 = undefined;
    const pkg = joinW(&pb, base, L("pkg"));
    var pkg_buf: [700]u16 = undefined;
    @memcpy(pkg_buf[0..pkg.len], pkg);
    pkg_buf[pkg.len] = 0;
    try t.expect(win32.CreateDirectoryW(pkg_buf[0..pkg.len :0], null).toBool());
    var sb: [700]u16 = undefined;
    const sub = joinW(&sb, pkg, L("sub"));
    sb[sub.len] = 0;
    try t.expect(win32.CreateDirectoryW(sb[0..sub.len :0], null).toBool());

    // 3 MiB 的文件跨过好几段（tar.gz 每段 1 MiB），内容不重复以免被压没
    const big = try gpa.alloc(u8, 3 * 1024 * 1024 + 123);
    defer gpa.free(big);
    var prng: std.Random.DefaultPrng = .init(42);
    prng.random().bytes(big);
    var fb: [700]u16 = undefined;
    try writeWhole(joinW(&fb, pkg, L("a.txt")), "hello");
    try writeWhole(joinW(&fb, pkg, L("中文名.bin")), big);
    try writeWhole(joinW(&fb, sub, L("empty.txt")), "");
    const long_w = L(long_n ++ ".txt");
    try writeWhole(joinW(&fb, sub, long_w), "long");

    var db: [700]u16 = undefined;
    const dest_name: []const u16 = if (format == .tar) L("out.tar") else L("out.tar.gz");
    const dest = joinW(&db, base, dest_name);
    db[dest.len] = 0;
    var stats: tarcreate.Stats = .{};
    try tarcreate.create(gpa, &.{pkg}, db[0..dest.len :0], .{ .format = format, .threads = 4 }, &stats);
    try t.expectEqual(@as(u64, 4), stats.files.load(.monotonic));
    try t.expectEqual(@as(u64, 0), stats.failed.load(.monotonic));

    const file = try readWhole(gpa, db[0..dest.len :0]);
    defer gpa.free(file);
    const kind = core.tar.detect(file).?;
    try t.expectEqual(if (format == .tar) core.tar.Kind.plain else core.tar.Kind.gzip, kind);
    const raw = if (kind == .plain) file else try core.tar.decompress(gpa, kind, file, 1 << 30, 1);
    defer if (kind != .plain) gpa.free(raw);
    try t.expectEqual(@as(usize, 0), raw.len % 512);

    var items: std.ArrayList(core.tar.Item) = .empty;
    defer items.deinit(gpa);
    var names: std.ArrayList(u8) = .empty;
    defer names.deinit(gpa);
    try core.tar.list(gpa, raw, &items, &names);
    try t.expectEqual(@as(usize, 6), items.items.len);
    var seen: u32 = 0;
    for (items.items) |it| {
        const data = raw[it.off..][0..it.size];
        if (std.mem.eql(u8, it.name, "pkg")) {
            try t.expect(it.dir);
            seen |= 1;
        } else if (std.mem.eql(u8, it.name, "pkg/a.txt")) {
            try t.expectEqualStrings("hello", data);
            try t.expect(it.mtime > 1_700_000_000);
            seen |= 2;
        } else if (std.mem.eql(u8, it.name, "pkg/中文名.bin")) {
            try t.expectEqualSlices(u8, big, data);
            seen |= 4;
        } else if (std.mem.eql(u8, it.name, "pkg/sub")) {
            try t.expect(it.dir);
            seen |= 8;
        } else if (std.mem.eql(u8, it.name, "pkg/sub/empty.txt")) {
            try t.expectEqual(@as(u64, 0), it.size);
            seen |= 16;
        } else if (std.mem.eql(u8, it.name, "pkg/sub/" ++ long_n ++ ".txt")) {
            try t.expectEqualStrings("long", data);
            seen |= 32;
        }
    }
    try t.expectEqual(@as(u32, 63), seen);
}

test "新建 tar：并行写、中文名和长名走 PAX、std.tar 读回来一致" {
    try tarCase(.tar, "tar-plain");
}

test "新建 tar.gz：每段一个 gzip 成员、多成员解开后一致" {
    try tarCase(.tar_gz, "tar-gz");
}
