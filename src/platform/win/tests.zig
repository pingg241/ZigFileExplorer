//! 只能在真 Windows 上运行的集成测试：验证 NT 调用和 COM vtable 槽位号在真实系统上是对的。
//! 在 Linux 上 `zig build test` 只编译它们，在 Windows（包括 CI）上会实际运行。

const std = @import("std");
const core = @import("core");
const dirscan = @import("dirscan.zig");
const win32 = @import("win32.zig");
const d2d = @import("d2d.zig");
const dwrite = @import("dwrite.zig");
const nt = @import("nt.zig");
const fastdelete = @import("fastdelete.zig");
const shell = @import("shell.zig");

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
    rt.popClip();
    const hr = rt.endDraw();
    if (hr < 0) {
        std.debug.print("EndDraw HRESULT = 0x{x}\n", .{@as(u32, @bitCast(hr))});
        return error.TestUnexpectedResult;
    }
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

test "注册表读 DWORD" {
    // 这个值在所有 Windows 上都存在（CurrentMajorVersionNumber 在 HKLM，不能用）；读一个肯定不存在的值验证返回 null。
    try t.expect(win32.readUserDword(L("Software\\zfe-does-not-exist-7c1d"), L("x")) == null);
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
