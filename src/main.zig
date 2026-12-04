//! zfe —— 用 Zig 写的高性能 Windows 文件资源管理器。
//!
//! 用法：zfe.exe [起始目录]
//!   不带参数时打开 %USERPROFILE%；参数无效时显示“此电脑”（驱动器列表）。

const std = @import("std");
const builtin = @import("builtin");
const core = @import("core");
const win32 = @import("platform/win/win32.zig");
const App = @import("ui/App.zig");
const benchmode = @import("benchmode.zig");
const mft = @import("platform/win/mft.zig");

comptime {
    if (builtin.target.os.tag != .windows) @compileError("zfe 只支持 Windows 目标");
}

extern "kernel32" fn SetUnhandledExceptionFilter(?*const fn (*std.os.windows.EXCEPTION_POINTERS) callconv(.winapi) c_long) callconv(.winapi) ?*anyopaque;

/// 没人处理的异常（访问违规之类）：把异常和带符号的调用栈写到 stderr（zfe.pdb 在旁边时有函数名和行号），
/// 端到端测试把 stderr 重定向到文件，崩了就能看到崩在哪。只接“没人处理”的，不像向量异常处理那样
/// 连 Shell 扩展自己 __try 住的首次异常也拦。平时 stderr 没有地方去，写不出去就什么也不做。
fn crashFilter(info: *std.os.windows.EXCEPTION_POINTERS) callconv(.winapi) c_long {
    const windows = std.os.windows;
    const rec = info.ExceptionRecord;
    const name: []const u8, const addr: ?usize = switch (rec.ExceptionCode) {
        windows.EXCEPTION_ACCESS_VIOLATION => .{ "Segmentation fault", rec.ExceptionInformation[1] },
        windows.EXCEPTION_ILLEGAL_INSTRUCTION => .{ "Illegal instruction", info.ContextRecord.getRegs().ip },
        windows.EXCEPTION_STACK_OVERFLOW => .{ "Stack overflow", null },
        windows.EXCEPTION_DATATYPE_MISALIGNMENT => .{ "Unaligned memory access", null },
        else => .{ "Unhandled exception", rec.ExceptionCode },
    };
    std.debug.defaultHandleSegfault(addr, name, &std.debug.cpu_context.fromWindowsContext(info.ContextRecord));
}

pub fn main(init: std.process.Init) !void {
    benchmode.markStart();
    _ = SetUnhandledExceptionFilter(crashFilter);
    // 界面语言要在建任何界面之前定
    core.i18n.english = @import("ui/settings.zig").englishFor(@import("ui/settings.zig").readLanguage());
    const gpa = init.gpa;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    const bench = benchmode.parse(args);
    // 要开窗口的话，建渲染目标要的 Direct3D 先在后台准备（见 gpuwarm.zig）
    if (bench == null or (bench.?.mode != .list and bench.?.mode != .index)) @import("platform/win/gpuwarm.zig").start();
    // 每显示器 DPI 感知 v2：文字在高分屏和混合 DPI 多屏下都清晰（Windows 10 1703+）。
    _ = win32.SetProcessDpiAwarenessContext(win32.DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2);
    // ShellExecuteW 打开文件时，某些文件关联处理程序需要 COM（MS 文档建议 STA）。
    _ = win32.CoInitializeEx(null, win32.COINIT_APARTMENTTHREADED | win32.COINIT_DISABLE_OLE1DDE);
    // 复制 / 剪切（Shell 的 copy、cut 动词）用 OleSetClipboard，没有 OleInitialize 会失败（CO_E_NOTINITIALIZED）。
    // 之前已经用 CoInitializeEx 进了 STA，这里再调用只会多做 OLE 那部分初始化。
    _ = win32.OleInitialize(null);

    const start = try startPath(arena, init);
    if (bench) |b| switch (b.mode) {
        .list => return benchmode.runList(init.io, gpa, start orelse &.{}, b.out),
        .index => return benchmode.runIndex(init.io, gpa, b.out),
        else => {},
    };

    // 计时对象在建窗口之前就要有：App.create 里 UpdateWindow 画的就是第一帧
    var startup: benchmode.Startup = undefined;
    if (bench) |b| {
        startup = .{ .io = init.io, .gpa = gpa, .out = b.out, .mode = b.mode };
        benchmode.recording = b.mode == .startup;
    }
    benchmode.phase("args");
    _ = App.create(gpa, start, if (bench != null) &startup else null) catch |e| {
        fatal(e);
        return e;
    };
    if (bench == null) {
        // 以管理员运行时给本地 NTFS 卷建文件名索引（搜索用）；不是管理员什么也不做。启动计时时不建，免得干扰。
        mft.startIndexing(gpa);
    }

    var msg: win32.MSG = undefined;
    while (win32.GetMessageW(&msg, null, 0, 0).toBool()) {
        _ = win32.TranslateMessage(&msg);
        _ = win32.DispatchMessageW(&msg);
    }
}

/// 起始目录：命令行参数；没有参数时为 null，按“文件夹选项”里的“打开 zfe 时打开”（资源管理器的 LaunchTo）。
fn startPath(arena: std.mem.Allocator, init: std.process.Init) !?[]u16 {
    const args = try init.minimal.args.toSlice(arena);
    if (args.len <= 1) return null;
    var arg: []const u8 = args[1];
    // 注册表里的命令是 "zfe.exe" "%1"：打开驱动器时 %1 是 C:\，命令行解析把 \" 当成转义的引号，
    // 拿到的是 C:"（路径里不会有引号，去掉就是了；C: 再补回 \，免得被当成 C 盘的当前目录）
    while (arg.len > 0 and arg[arg.len - 1] == '"') arg = arg[0 .. arg.len - 1];
    if (arg.len == 2 and arg[1] == ':') arg = try std.fmt.allocPrint(arena, "{s}\\", .{arg});
    const wide = std.unicode.wtf8ToWtf16LeAlloc(arena, arg) catch return &.{};
    if (@import("platform/win/wsl.zig").isRoot(wide)) return wide;
    return core.path.normalize(wide) catch &.{};
}

fn fatal(e: anyerror) void {
    var buf: [128]u16 = undefined;
    const name = @errorName(e);
    const prefix = std.unicode.utf8ToUtf16LeStringLiteral("启动失败：");
    @memcpy(buf[0..prefix.len], prefix);
    const n = @min(name.len, buf.len - prefix.len - 1);
    for (name[0..n], 0..) |c, i| buf[prefix.len + i] = c;
    buf[prefix.len + n] = 0;
    _ = win32.MessageBoxW(null, buf[0 .. prefix.len + n :0], std.unicode.utf8ToUtf16LeStringLiteral("zfe"), win32.MB_OK | win32.MB_ICONERROR);
}

test {
    _ = @import("platform/win/dirscan.zig");
    _ = @import("platform/win/wsl.zig");
    _ = @import("ui/icons.zig");
    _ = @import("ui/navpane.zig");
    _ = @import("platform/win/tests.zig");
    _ = @import("platform/win/fastdelete.zig");
    _ = @import("platform/win/fastcopy.zig");
    _ = @import("platform/win/shell.zig");
    _ = @import("ui/App.zig");
    _ = @import("ui/uia.zig");
    _ = @import("platform/win/defaultfm.zig");
    _ = @import("platform/win/shellns.zig");
    _ = @import("platform/win/libarchive.zig");
    _ = @import("ui/devview.zig");
    _ = @import("ui/palette.zig");
    _ = @import("ui/libview.zig");
    _ = @import("ui/history.zig");
    _ = @import("ui/detailspane.zig");
    _ = @import("ui/transfer.zig");
    _ = @import("ui/conflicteach.zig");
    _ = @import("ui/infotip.zig");
    _ = @import("ui/colfilter.zig");
    _ = @import("ui/folderopts.zig");
}
