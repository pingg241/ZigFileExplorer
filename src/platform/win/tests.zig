//! 只能在真 Windows 上运行的集成测试：验证 NT 调用和 COM vtable 槽位号在真实系统上是对的。
//! 在 Linux 上 `zig build test` 只编译它们，在 Windows（包括 CI）上会实际运行。

const std = @import("std");
const core = @import("core");
const dirscan = @import("dirscan.zig");
const win32 = @import("win32.zig");
const d2d = @import("d2d.zig");
const dwrite = @import("dwrite.zig");

const L = std.unicode.utf8ToUtf16LeStringLiteral;
const t = std.testing;

var never_cancel: std.atomic.Value(u32) = .init(0);

fn scanPath(gpa: std.mem.Allocator, win_path: []const u16, list: *core.entries.List) dirscan.Error!void {
    var nt_buf: [1024]u16 = undefined;
    const nt = core.path.toNt(&nt_buf, win_path) catch return error.BadPathName;
    const buf = try gpa.alignedAlloc(u8, .@"8", dirscan.buffer_size);
    defer gpa.free(buf);
    try dirscan.scan(gpa, nt, list, buf[0..dirscan.buffer_size], .{ .current = &never_cancel, .mine = 0 });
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
    rt.drawText(L("你好 zfe 😀"), fmt, .{ .left = 0, .top = 70, .right = 200, .bottom = 90 }, b, d2d.DRAW_TEXT_OPTIONS_CLIP | d2d.DRAW_TEXT_OPTIONS_ENABLE_COLOR_FONT);
    rt.popClip();
    const hr = rt.endDraw();
    if (hr < 0) {
        std.debug.print("EndDraw HRESULT = 0x{x}\n", .{@as(u32, @bitCast(hr))});
        return error.TestUnexpectedResult;
    }
}
