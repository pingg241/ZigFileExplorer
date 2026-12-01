//! zfe-bench：把自己用 NT 原生 API 写的实现，和 Windows 自带的各种做法放在一起实测。
//!
//! 原则（用户要求）：凡是想复用系统 API 的地方都先比一比，自己写的没有明显提升才用系统的。
//! CI 每次都会跑一遍，结果写进 Actions 的 Job Summary。
//!
//! 用法：zfe-bench.exe [规模倍数，默认 1]
//!
//! 测什么：
//!   1. 枚举目录：NtQueryDirectoryFile（zfe 在用）/ FindFirstFileExW(Basic, LARGE_FETCH) /
//!      FindFirstFileW / IShellFolder::EnumObjects（资源管理器用的 Shell 命名空间）。
//!   2. 永久删除一棵目录树：zfe 并行 POSIX 删除 / 单线程 / 传统删除语义 /
//!      FindFirstFileExW+DeleteFileW+RemoveDirectoryW 递归 / SHFileOperationW / IFileOperation /
//!      Zig 标准库 Dir.deleteTree；另外测一下 IFileOperation 删到回收站作参考（语义不同，没有自研替代）。

const std = @import("std");
const builtin = @import("builtin");
const core = @import("core");
const win32 = @import("platform/win/win32.zig");
const nt = @import("platform/win/nt.zig");
const dirscan = @import("platform/win/dirscan.zig");
const fastdelete = @import("platform/win/fastdelete.zig");
const shell = @import("platform/win/shell.zig");

const windows = std.os.windows;
const ntdll = windows.ntdll;
const L = std.unicode.utf8ToUtf16LeStringLiteral;

comptime {
    if (builtin.target.os.tag != .windows) @compileError("zfe-bench 只支持 Windows 目标");
}

var out: *std.Io.Writer = undefined;
var io_global: std.Io = undefined;

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    io_global = init.io;
    var out_buf: [4096]u8 = undefined;
    var fw = std.Io.File.stdout().writer(init.io, &out_buf);
    out = &fw.interface;
    defer out.flush() catch {};

    _ = win32.CoInitializeEx(null, win32.COINIT_APARTMENTTHREADED | win32.COINIT_DISABLE_OLE1DDE);

    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const scale: u32 = if (args.len > 1) std.fmt.parseInt(u32, args[1], 10) catch 1 else 1;

    // 工作目录：%TEMP%\zfe-bench-<pid>
    var base_buf: [512]u16 = undefined;
    const tlen = win32.GetTempPathW(base_buf.len, &base_buf);
    if (tlen == 0 or tlen > 400) return error.NoTempDir;
    var base: std.ArrayList(u16) = .empty;
    defer base.deinit(gpa);
    try base.appendSlice(gpa, base_buf[0..tlen]);
    if (base.items[base.items.len - 1] != '\\') try base.append(gpa, '\\');
    var pid_buf: [32]u8 = undefined;
    const pid_s = try std.fmt.bufPrint(&pid_buf, "zfe-bench-{d}", .{win32.GetCurrentProcessId()});
    for (pid_s) |c| try base.append(gpa, c);
    try base.append(gpa, 0);
    const base_z: [:0]const u16 = base.items[0 .. base.items.len - 1 :0];
    _ = win32.CreateDirectoryW(base_z, null);
    defer cleanup(gpa, base_z);

    try out.print("## zfe 基准对比（Windows {d}，{d} 个逻辑处理器）\n\n", .{ windowsBuild(), std.Thread.getCpuCount() catch 0 });
    try out.print("计时用 QueryPerformanceCounter。每种做法的条件完全相同，表里是多轮中最好的一次（磁盘缓存已热）。\n\n", .{});
    try out.flush();

    try benchEnumerate(gpa, base_z, scale);
    try benchDelete(gpa, base_z, scale);
}

fn windowsBuild() u32 {
    var v: windows.RTL_OSVERSIONINFOW = undefined;
    v.dwOSVersionInfoSize = @sizeOf(windows.RTL_OSVERSIONINFOW);
    _ = ntdll.RtlGetVersion(&v);
    return v.dwBuildNumber;
}

// ============================================================================ 计时

fn qpc() i64 {
    var v: i64 = 0;
    _ = ntdll.RtlQueryPerformanceCounter(&v);
    return v;
}

fn msSince(t0: i64) f64 {
    var freq: i64 = 1;
    _ = ntdll.RtlQueryPerformanceFrequency(&freq);
    return @as(f64, @floatFromInt(qpc() - t0)) * 1000.0 / @as(f64, @floatFromInt(freq));
}

// ============================================================================ 路径小工具

const PathBuf = struct {
    buf: [4096]u16 = undefined,
    len: usize = 0,

    fn set(p: *PathBuf, s: []const u16) *PathBuf {
        @memcpy(p.buf[0..s.len], s);
        p.len = s.len;
        p.buf[p.len] = 0;
        return p;
    }
    fn push(p: *PathBuf, s: []const u16) void {
        if (p.len > 0 and p.buf[p.len - 1] != '\\') {
            p.buf[p.len] = '\\';
            p.len += 1;
        }
        @memcpy(p.buf[p.len..][0..s.len], s);
        p.len += s.len;
        p.buf[p.len] = 0;
    }
    fn pushAscii(p: *PathBuf, comptime fmt: []const u8, args: anytype) void {
        var tmp: [64]u8 = undefined;
        const s = std.fmt.bufPrint(&tmp, fmt, args) catch unreachable;
        var w: [64]u16 = undefined;
        for (s, 0..) |c, i| w[i] = c;
        p.push(w[0..s.len]);
    }
    fn z(p: *const PathBuf) [:0]const u16 {
        return p.buf[0..p.len :0];
    }
    fn slice(p: *const PathBuf) []const u16 {
        return p.buf[0..p.len];
    }
};

fn toNt(buf: *[4200]u16, win: []const u16) []const u16 {
    return core.path.toNt(buf, win) catch unreachable;
}

// ============================================================================ 造测试数据（NT 相对句柄，不计时）

const file_payload: [1024]u8 = @splat('z'); // 1 KiB：超过 MFT 记录内驻留上限，是真正占簇的文件

const Shape = struct {
    dirs: u32,
    subs: u32,
    files: u32,
    fn total(s: Shape) u64 {
        return @as(u64, s.dirs) * s.subs * s.files;
    }
};

fn ntCreateDir(parent: ?nt.HANDLE, name: []const u16) !nt.HANDLE {
    return switch (nt.open(parent, name, .{ .SPECIFIC = .{ .FILE_DIRECTORY = .{ .LIST = true, .TRAVERSE = true, .ADD_FILE = true, .ADD_SUBDIRECTORY = true } } }, .OPEN_IF, .{ .dir = true }, .{})) {
        .ok => |h| h,
        .err => |e| {
            std.debug.print("创建目录失败：{t}\n", .{e});
            return error.CreateFailed;
        },
    };
}

fn ntCreateFile(parent: nt.HANDLE, name: []const u16, readonly: bool) !void {
    const h = switch (nt.open(parent, name, .{ .SPECIFIC = .{ .FILE = .{ .WRITE_DATA = true } } }, .CREATE, .{ .non_dir = true }, .{ .READONLY = readonly, .NORMAL = !readonly })) {
        .ok => |h| h,
        .err => |e| {
            std.debug.print("创建文件失败：{t}\n", .{e});
            return error.CreateFailed;
        },
    };
    defer nt.close(h);
    var written: u32 = 0;
    _ = win32.WriteFile(h, &file_payload, file_payload.len, &written, null);
}

fn asciiName(buf: *[32]u16, comptime fmt: []const u8, args: anytype) []const u16 {
    var tmp: [32]u8 = undefined;
    const s = std.fmt.bufPrint(&tmp, fmt, args) catch unreachable;
    for (s, 0..) |c, i| buf[i] = c;
    return buf[0..s.len];
}

/// root\d{i}\s{j}\f{k}.txt；每 16 个文件有一个只读（.git 对象之类的只读文件很常见）。
fn makeTree(root: []const u16, shape: Shape) !void {
    var ntb: [4200]u16 = undefined;
    const top = try ntCreateDir(null, toNt(&ntb, root));
    defer nt.close(top);
    var nb: [32]u16 = undefined;
    var n: u32 = 0;
    for (0..shape.dirs) |i| {
        const d = try ntCreateDir(top, asciiName(&nb, "d{d}", .{i}));
        defer nt.close(d);
        for (0..shape.subs) |j| {
            const s = try ntCreateDir(d, asciiName(&nb, "s{d}", .{j}));
            defer nt.close(s);
            for (0..shape.files) |k| {
                n += 1;
                try ntCreateFile(s, asciiName(&nb, "f{d}.txt", .{k}), n % 16 == 0);
            }
        }
    }
}

fn exists(path: [:0]const u16) bool {
    return win32.GetFileAttributesW(path) != win32.INVALID_FILE_ATTRIBUTES;
}

fn cleanup(gpa: std.mem.Allocator, base_z: [:0]const u16) void {
    var stats: fastdelete.Stats = .{};
    var ntb: [4200]u16 = undefined;
    const parent = core.path.parent(base_z) orelse return;
    const name = base_z[parent.len + @intFromBool(parent[parent.len - 1] != '\\') ..];
    fastdelete.deleteItems(gpa, toNt(&ntb, parent), &.{name}, .{}, &stats) catch {};
}

// ============================================================================ 1. 枚举

const EnumFn = *const fn (std.mem.Allocator, [:0]const u16, *core.entries.List) anyerror!void;

fn enumNt(gpa: std.mem.Allocator, path: [:0]const u16, list: *core.entries.List) !void {
    var ntb: [4200]u16 = undefined;
    const buf = try gpa.alignedAlloc(u8, .@"8", dirscan.buffer_size);
    defer gpa.free(buf);
    var never: std.atomic.Value(u32) = .init(0);
    try dirscan.scan(gpa, toNt(&ntb, path), list, buf[0..dirscan.buffer_size], .{ .current = &never, .mine = 0 });
}

fn enumFind(comptime ex: bool) EnumFn {
    return struct {
        fn f(gpa: std.mem.Allocator, path: [:0]const u16, list: *core.entries.List) !void {
            var pb: PathBuf = .{};
            _ = pb.set(path);
            pb.push(L("*"));
            var fd: win32.WIN32_FIND_DATAW = undefined;
            const h = if (ex)
                win32.FindFirstFileExW(pb.z(), win32.FindExInfoBasic, &fd, win32.FindExSearchNameMatch, null, win32.FIND_FIRST_EX_LARGE_FETCH)
            else
                win32.FindFirstFileW(pb.z(), &fd);
            if (h == win32.INVALID_HANDLE_VALUE) return error.FindFailed;
            defer _ = win32.FindClose(h);
            while (true) {
                const name = std.mem.sliceTo(&fd.cFileName, 0);
                if (!(name.len == 1 and name[0] == '.') and !(name.len == 2 and name[0] == '.' and name[1] == '.')) {
                    const attrs: windows.FILE.ATTRIBUTE = @bitCast(fd.dwFileAttributes);
                    try list.append(gpa, name, .{
                        .attrs = attrs,
                        .size = (@as(u64, fd.nFileSizeHigh) << 32) | fd.nFileSizeLow,
                        .mtime = @bitCast((@as(u64, fd.ftLastWriteTime.dwHighDateTime) << 32) | fd.ftLastWriteTime.dwLowDateTime),
                        .reparse_tag = if (attrs.REPARSE_POINT) fd.dwReserved0 else 0,
                    });
                }
                if (!win32.FindNextFileW(h, &fd).toBool()) break;
            }
        }
    }.f;
}

/// 资源管理器的做法：Shell 命名空间。这里只取名字（资源管理器还会再取属性、图标、详细信息列），
/// 对 Shell 已经是最有利的比法。
fn enumShell(gpa: std.mem.Allocator, path: [:0]const u16, list: *core.entries.List) !void {
    const folder = try shell.IShellFolder.fromPath(path);
    defer folder.release();
    const e = try folder.enumObjects(shell.SHCONTF_FOLDERS | shell.SHCONTF_NONFOLDERS | shell.SHCONTF_INCLUDEHIDDEN);
    defer e.release();
    var pidls: [64]?*shell.ITEMIDLIST = undefined;
    while (true) {
        const n = e.next(&pidls);
        if (n == 0) break;
        for (pidls[0..n]) |pidl| {
            defer win32.CoTaskMemFree(pidl);
            var sr: shell.STRRET = undefined;
            folder.getDisplayNameOf(pidl.?, shell.SHGDN_INFOLDER | shell.SHGDN_FORPARSING, &sr) catch continue;
            var s: ?[*:0]u16 = null;
            if (shell.StrRetToStrW(&sr, pidl, &s) < 0) continue;
            defer win32.CoTaskMemFree(s);
            try list.append(gpa, std.mem.span(s.?), .{ .attrs = .{}, .size = 0, .mtime = 0 });
        }
    }
}

fn benchEnumerate(gpa: std.mem.Allocator, base: [:0]const u16, scale: u32) !void {
    // 一个 2 万个文件的平坦目录（node_modules、照片文件夹之类的典型情况）
    var flat: PathBuf = .{};
    _ = flat.set(base);
    flat.push(L("flat"));
    const flat_n = 20000 * scale;
    {
        try out.print("准备：创建 {d} 个文件的平坦目录…\n", .{flat_n});
        try out.flush();
        var ntb: [4200]u16 = undefined;
        const h = try ntCreateDir(null, toNt(&ntb, flat.slice()));
        defer nt.close(h);
        var nb: [32]u16 = undefined;
        for (0..flat_n) |k| try ntCreateFile(h, asciiName(&nb, "file-{d:0>6}.dat", .{k}), false);
    }

    const targets = [_]struct { label: []const u8, path: [:0]const u16 }{
        .{ .label = "C:\\Windows\\System32", .path = L("C:\\Windows\\System32") },
        .{ .label = "2 万文件平坦目录", .path = flat.z() },
    };
    const methods = [_]struct { label: []const u8, f: EnumFn, rounds: u32 }{
        .{ .label = "**NtQueryDirectoryFile 64 KiB（zfe）**", .f = enumNt, .rounds = 15 },
        .{ .label = "FindFirstFileExW（Basic + LARGE_FETCH）", .f = enumFind(true), .rounds = 15 },
        .{ .label = "FindFirstFileW（默认）", .f = enumFind(false), .rounds = 15 },
        .{ .label = "IShellFolder::EnumObjects（资源管理器）", .f = enumShell, .rounds = 5 },
    };

    try out.print("\n### 1. 枚举一个目录（取名字、属性、大小、时间，存进 zfe 的列表结构）\n\n", .{});
    try out.print("| 做法 | {s} | {s} |\n|---|---:|---:|\n", .{ targets[0].label, targets[1].label });
    var base_ms: [targets.len]f64 = undefined;
    for (methods, 0..) |m, mi| {
        try out.print("| {s} |", .{m.label});
        for (targets, 0..) |tg, ti| {
            var best: f64 = std.math.inf(f64);
            var count: usize = 0;
            var r: u32 = 0;
            while (r < m.rounds + 1) : (r += 1) { // 第一轮只预热
                var list: core.entries.List = .{};
                defer list.deinit(gpa);
                const t0 = qpc();
                m.f(gpa, tg.path, &list) catch |e| {
                    try out.print(" 失败（{t}） |", .{e});
                    break;
                };
                const ms = msSince(t0);
                if (r > 0) best = @min(best, ms);
                count = list.len();
            } else {
                if (mi == 0) base_ms[ti] = best;
                if (mi == 0) {
                    try out.print(" {d:.2} ms（{d} 项） |", .{ best, count });
                } else {
                    try out.print(" {d:.2} ms（{d:.1}×） |", .{ best, best / base_ms[ti] });
                }
            }
        }
        try out.print("\n", .{});
        try out.flush();
    }
    try out.print("\n倍数 = 该做法耗时 ÷ zfe 耗时（大于 1 表示比 zfe 慢）。\n", .{});
}

// ============================================================================ 2. 删除

const DeleteFn = *const fn (std.mem.Allocator, [:0]const u16) anyerror!void;

fn delZfe(comptime threads: u32, comptime mode: nt.DeleteMode) DeleteFn {
    return struct {
        fn f(gpa: std.mem.Allocator, path: [:0]const u16) !void {
            var stats: fastdelete.Stats = .{};
            var ntb: [4200]u16 = undefined;
            const parent = core.path.parent(path).?;
            const name = path[parent.len + @intFromBool(parent[parent.len - 1] != '\\') ..];
            try fastdelete.deleteItems(gpa, toNt(&ntb, parent), &.{name}, .{ .threads = threads, .mode = mode }, &stats);
            if (stats.failed.load(.monotonic) != 0) {
                std.debug.print("zfe 删除有 {d} 个失败，第一个：{?t}\n", .{ stats.failed.load(.monotonic), stats.firstError() });
                return error.DeleteFailed;
            }
        }
    }.f;
}

/// 大多数工具的写法：FindFirstFileExW 递归 + DeleteFileW / RemoveDirectoryW，只读文件先改属性。
fn delWin32(gpa: std.mem.Allocator, path: [:0]const u16) !void {
    _ = gpa;
    var pb: PathBuf = .{};
    _ = pb.set(path);
    try win32Rec(&pb);
}

fn win32Rec(pb: *PathBuf) !void {
    const saved = pb.len;
    pb.push(L("*"));
    var fd: win32.WIN32_FIND_DATAW = undefined;
    const h = win32.FindFirstFileExW(pb.z(), win32.FindExInfoBasic, &fd, win32.FindExSearchNameMatch, null, win32.FIND_FIRST_EX_LARGE_FETCH);
    pb.len = saved;
    pb.buf[saved] = 0;
    if (h == win32.INVALID_HANDLE_VALUE) return error.FindFailed;
    defer _ = win32.FindClose(h);
    while (true) {
        const name = std.mem.sliceTo(&fd.cFileName, 0);
        if (!(name.len == 1 and name[0] == '.') and !(name.len == 2 and name[0] == '.' and name[1] == '.')) {
            pb.push(name);
            const is_dir = fd.dwFileAttributes & 0x10 != 0;
            const is_link = fd.dwFileAttributes & 0x400 != 0;
            if (is_dir and !is_link) {
                try win32Rec(pb);
            } else if (is_dir) {
                _ = win32.RemoveDirectoryW(pb.z());
            } else if (!win32.DeleteFileW(pb.z()).toBool()) {
                _ = win32.SetFileAttributesW(pb.z(), win32.FILE_ATTRIBUTE_NORMAL);
                if (!win32.DeleteFileW(pb.z()).toBool()) return error.DeleteFailed;
            }
            pb.len = saved;
            pb.buf[saved] = 0;
        }
        if (!win32.FindNextFileW(h, &fd).toBool()) break;
    }
    if (!win32.RemoveDirectoryW(pb.z()).toBool()) return error.RemoveDirFailed;
}

fn delSHFileOperation(gpa: std.mem.Allocator, path: [:0]const u16) !void {
    const from = try gpa.alloc(u16, path.len + 2);
    defer gpa.free(from);
    @memcpy(from[0..path.len], path);
    from[path.len] = 0;
    from[path.len + 1] = 0;
    var op: shell.SHFILEOPSTRUCTW = .{ .wFunc = shell.FO_DELETE, .pFrom = from.ptr, .fFlags = shell.FOF_NO_UI };
    const rc = shell.SHFileOperationW(&op);
    if (rc != 0) {
        std.debug.print("SHFileOperationW 返回 0x{x}\n", .{rc});
        return error.ShellFailed;
    }
}

fn delIFileOperation(comptime recycle: bool) DeleteFn {
    return struct {
        fn f(gpa: std.mem.Allocator, path: [:0]const u16) !void {
            _ = gpa;
            const op = try shell.IFileOperation.create();
            defer op.release();
            try op.setOperationFlags(if (recycle) shell.FOF_NO_UI | shell.FOF_ALLOWUNDO | shell.FOFX_RECYCLEONDELETE else shell.FOF_NO_UI);
            const item = try shell.IShellItem.fromPath(path);
            defer item.release();
            try op.deleteItem(item);
            try op.performOperations();
            if (op.anyOperationsAborted()) return error.Aborted;
        }
    }.f;
}

fn delZigStd(gpa: std.mem.Allocator, path: [:0]const u16) !void {
    const utf8 = try std.unicode.wtf16LeToWtf8Alloc(gpa, path);
    defer gpa.free(utf8);
    try std.Io.Dir.cwd().deleteTree(io_global, utf8);
}

fn benchDelete(gpa: std.mem.Allocator, base: [:0]const u16, scale: u32) !void {
    const shape: Shape = .{ .dirs = 40 * scale, .subs = 5, .files = 50 };
    const methods = [_]struct { label: []const u8, f: DeleteFn }{
        .{ .label = "**zfe 并行 + POSIX 删除语义**", .f = delZfe(0, .posix) },
        .{ .label = "zfe 单线程 + POSIX 删除语义", .f = delZfe(1, .posix) },
        .{ .label = "zfe 并行 + 传统删除语义", .f = delZfe(0, .legacy) },
        .{ .label = "Zig 标准库 Dir.deleteTree", .f = delZigStd },
        .{ .label = "FindFirstFileExW + DeleteFileW 递归", .f = delWin32 },
        .{ .label = "SHFileOperationW（永久删除，无界面）", .f = delSHFileOperation },
        .{ .label = "IFileOperation（永久删除，无界面）", .f = delIFileOperation(false) },
        .{ .label = "IFileOperation 删到回收站（参考：语义不同）", .f = delIFileOperation(true) },
    };
    const rounds = 2;

    try out.print("\n### 2. 永久删除一棵目录树（{d} 个 1 KiB 文件，{d} 个文件夹，1/16 只读）\n\n", .{ shape.total(), shape.dirs * (shape.subs + 1) + 1 });
    try out.print("| 做法 | 最好一轮 | 每秒文件数 | 相对 zfe |\n|---|---:|---:|---:|\n", .{});
    try out.flush();

    var zfe_ms: f64 = 0;
    for (methods, 0..) |m, mi| {
        var best: f64 = std.math.inf(f64);
        var failed: ?anyerror = null;
        for (0..rounds) |r| {
            var tree: PathBuf = .{};
            _ = tree.set(base);
            tree.pushAscii("tree-{d}-{d}", .{ mi, r });
            try makeTree(tree.slice(), shape);
            const t0 = qpc();
            m.f(gpa, tree.z()) catch |e| {
                failed = e;
            };
            const ms = msSince(t0);
            if (exists(tree.z())) {
                if (failed == null) failed = error.NotFullyDeleted;
                cleanup(gpa, tree.z());
            }
            if (failed != null) break;
            best = @min(best, ms);
        }
        if (failed) |e| {
            try out.print("| {s} | 失败：{t} | | |\n", .{ m.label, e });
        } else {
            if (mi == 0) zfe_ms = best;
            const per_s = @as(f64, @floatFromInt(shape.total())) / (best / 1000.0);
            try out.print("| {s} | {d:.0} ms | {d:.0} | {d:.2}× |\n", .{ m.label, best, per_s, best / zfe_ms });
        }
        try out.flush();
    }
    try out.print("\n“相对 zfe” = 该做法耗时 ÷ zfe 并行耗时（大于 1 表示比 zfe 慢）。\n", .{});
}
