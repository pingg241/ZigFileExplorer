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
const fastcopy = @import("platform/win/fastcopy.zig");
const icons = @import("ui/icons.zig");
const preview = @import("ui/preview.zig");
const prevhost = @import("platform/win/prevhost.zig");
const mft = @import("platform/win/mft.zig");
const search = @import("platform/win/search.zig");
const com = @import("platform/win/com.zig");
const recycle_op = @import("platform/win/recycle.zig");
const recyclebin = @import("platform/win/recyclebin.zig");
const ziparchive = @import("platform/win/ziparchive.zig");
const zipcreate = @import("platform/win/zipcreate.zig");
const tarcreate = @import("platform/win/tarcreate.zig");
const sevenzipcreate = @import("platform/win/sevenzipcreate.zig");
const mediaprops = @import("platform/win/mediaprops.zig");
const propgroups = @import("platform/win/propgroups.zig");
const typename = @import("ui/typename.zig");
const foldersize = @import("platform/win/foldersize.zig");
const contentsearch = @import("platform/win/contentsearch.zig");
const netshare = @import("platform/win/netshare.zig");
const volinfo = @import("platform/win/volinfo.zig");
const cloudroots = @import("platform/win/cloudroots.zig");
const recent = @import("platform/win/recent.zig");
const libraries = @import("platform/win/libraries.zig");
const netdiscover = @import("platform/win/netdiscover.zig");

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
    if (args.len > 2 and std.mem.eql(u8, args[1], "--list")) return listArchive(gpa, args[2]);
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
    _ = win32.CreateDirectoryW(base.items[0 .. base.items.len - 1 :0], null);
    // GitHub 的 Windows 机器上 %TEMP% 是 8.3 短名（C:\Users\RUNNER~1\…）；换成长文件名，
    // 和 Shell、回收站里记下的路径一致，按路径对比结果时才对得上。
    {
        var long: [1024]u16 = undefined;
        const ln = win32.GetLongPathNameW(base.items[0 .. base.items.len - 1 :0], &long, long.len);
        if (ln > 0 and ln < long.len) {
            base.clearRetainingCapacity();
            try base.appendSlice(gpa, long[0..ln]);
            try base.append(gpa, 0);
        }
    }
    const base_z: [:0]const u16 = base.items[0 .. base.items.len - 1 :0];
    defer cleanup(gpa, base_z);

    try out.print("## zfe 基准对比（Windows {d}，{d} 个逻辑处理器）\n\n", .{ windowsBuild(), std.Thread.getCpuCount() catch 0 });
    try out.print("计时用 QueryPerformanceCounter。每种做法的条件完全相同，表里是多轮中最好的一次（磁盘缓存已热）。\n\n", .{});
    try out.flush();

    try benchEnumerate(gpa, base_z, scale);
    try benchDelete(gpa, base_z, scale);
    try benchRename(gpa, base_z, scale);
    try benchCopyTree(gpa, base_z, scale);
    try benchCopyBig(gpa, base_z, scale);
    try benchMove(gpa, base_z, scale);
    try benchIcons(gpa, scale);
    try benchSearch(gpa);
    try benchThumbs(gpa, base_z, scale);
    try benchPreview(gpa, base_z);
    try benchIndex(gpa, base_z);
    try benchPinyin(gpa);
    try benchRecycleBin(gpa, base_z);
    try benchZip(gpa, base_z);
    try benchZipCreate(gpa, base_z);
    try benchTypeNames(gpa);
    try benchFolderSizes(gpa);
    try benchContent(gpa, base_z);
    try benchShares(gpa);
    try benchTar(gpa, base_z);
    try benchSeven(gpa, base_z);
    try benchXz(gpa);
    try benchVolumes();
    try benchNewMenu(base_z);
    try benchCloudRoots();
    try benchLnk(base_z);
    try benchLibraries(base_z);
    try benchNetwork();
    try benchTarCreate(gpa, base_z);
    try benchMediaProps(gpa, base_z);
    try benchSevenCreate(gpa, base_z);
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
    return shDelete(gpa, path, shell.FOF_NO_UI);
}

fn shDelete(gpa: std.mem.Allocator, path: [:0]const u16, flags: u16) !void {
    const from = try gpa.alloc(u16, path.len + 2);
    defer gpa.free(from);
    @memcpy(from[0..path.len], path);
    from[path.len] = 0;
    from[path.len + 1] = 0;
    var op: shell.SHFILEOPSTRUCTW = .{ .wFunc = shell.FO_DELETE, .pFrom = from.ptr, .fFlags = flags };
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
    try out.print("\n“相对 zfe” = 该做法耗时 ÷ zfe 并行耗时（大于 1 表示比 zfe 慢）。删到回收站的对比见第 13 节。\n", .{});
}

// ============================================================================ 3. 重命名

const RenameFn = *const fn ([:0]const u16, nt.HANDLE, []const []const u16, []const []const u16) anyerror!void;

/// zfe：目录句柄做根，NtSetInformationFile(FileRenameInformationEx)，只解析一个名字分量。
fn renNt(dir_path: [:0]const u16, dir: nt.HANDLE, from: []const []const u16, to: []const []const u16) !void {
    _ = dir_path;
    for (from, to) |a, b| {
        const rc = nt.renameAt(dir, a, b);
        if (rc != .SUCCESS) {
            std.debug.print("NT 重命名失败：{t}\n", .{rc});
            return error.RenameFailed;
        }
    }
}

fn renMoveFileEx(dir_path: [:0]const u16, dir: nt.HANDLE, from: []const []const u16, to: []const []const u16) !void {
    _ = dir;
    var a: PathBuf = .{};
    var b: PathBuf = .{};
    for (from, to) |x, y| {
        _ = a.set(dir_path);
        a.push(x);
        _ = b.set(dir_path);
        b.push(y);
        if (!win32.MoveFileExW(a.z(), b.z(), 0).toBool()) return error.RenameFailed;
    }
}

/// 资源管理器里按 F2 改名走的路径：每次一个 IFileOperation::RenameItem + PerformOperations。
fn renIFileOperation(dir_path: [:0]const u16, dir: nt.HANDLE, from: []const []const u16, to: []const []const u16) !void {
    _ = dir;
    var a: PathBuf = .{};
    var nb: [64]u16 = undefined;
    for (from, to) |x, y| {
        _ = a.set(dir_path);
        a.push(x);
        @memcpy(nb[0..y.len], y);
        nb[y.len] = 0;
        const op = try shell.IFileOperation.create();
        defer op.release();
        try op.setOperationFlags(shell.FOF_NO_UI);
        const item = try shell.IShellItem.fromPath(a.z());
        defer item.release();
        try op.renameItem(item, nb[0..y.len :0]);
        try op.performOperations();
        if (op.anyOperationsAborted()) return error.Aborted;
    }
}

fn renSHFileOperation(dir_path: [:0]const u16, dir: nt.HANDLE, from: []const []const u16, to: []const []const u16) !void {
    _ = dir;
    var a: PathBuf = .{};
    var b: PathBuf = .{};
    for (from, to) |x, y| {
        _ = a.set(dir_path);
        a.push(x);
        a.buf[a.len + 1] = 0; // 双 0 结尾
        _ = b.set(dir_path);
        b.push(y);
        b.buf[b.len + 1] = 0;
        var op: shell.SHFILEOPSTRUCTW = .{ .wFunc = shell.FO_RENAME, .pFrom = &a.buf, .pTo = &b.buf, .fFlags = shell.FOF_NO_UI };
        if (shell.SHFileOperationW(&op) != 0) return error.ShellFailed;
    }
}

fn benchRename(gpa: std.mem.Allocator, base: [:0]const u16, scale: u32) !void {
    const n: usize = 1000 * scale;
    var names_a = try gpa.alloc([]u16, n);
    defer gpa.free(names_a);
    var names_b = try gpa.alloc([]u16, n);
    defer gpa.free(names_b);
    const storage = try gpa.alloc(u16, n * 2 * 16);
    defer gpa.free(storage);
    for (0..n) |i| {
        var nb: [32]u16 = undefined;
        const a = asciiName(&nb, "a{d}.txt", .{i});
        names_a[i] = storage[i * 32 ..][0..a.len];
        @memcpy(names_a[i], a);
        const b = asciiName(&nb, "b{d}.txt", .{i});
        names_b[i] = storage[i * 32 + 16 ..][0..b.len];
        @memcpy(names_b[i], b);
    }
    const methods = [_]struct { label: []const u8, f: RenameFn }{
        .{ .label = "**NtSetInformationFile 相对句柄（zfe）**", .f = renNt },
        .{ .label = "MoveFileExW", .f = renMoveFileEx },
        .{ .label = "SHFileOperationW（FO_RENAME，无界面）", .f = renSHFileOperation },
        .{ .label = "IFileOperation::RenameItem（资源管理器 F2）", .f = renIFileOperation },
    };

    try out.print("\n### 3. 重命名（同一文件夹里 {d} 个文件逐个改名，每个做法改两遍取好的一遍）\n\n", .{n});
    try out.print("| 做法 | 总耗时 | 每次 | 相对 zfe |\n|---|---:|---:|---:|\n", .{});
    try out.flush();

    var dir_path: PathBuf = .{};
    _ = dir_path.set(base);
    dir_path.pushAscii("rename", .{});
    var ntb: [4200]u16 = undefined;
    const dir = try ntCreateDir(null, toNt(&ntb, dir_path.slice()));
    defer nt.close(dir);
    for (names_a) |a| try ntCreateFile(dir, a, false);

    var zfe_ms: f64 = 0;
    for (methods, 0..) |m, mi| {
        var best: f64 = std.math.inf(f64);
        var failed: ?anyerror = null;
        // a→b 再 b→a，文件回到原名，下一个做法接着用
        for (0..2) |_| {
            var t0 = qpc();
            m.f(dir_path.z(), dir, names_a, names_b) catch |e| {
                failed = e;
            };
            if (failed != null) break;
            best = @min(best, msSince(t0));
            t0 = qpc();
            m.f(dir_path.z(), dir, names_b, names_a) catch |e| {
                failed = e;
            };
            if (failed != null) break;
            best = @min(best, msSince(t0));
        }
        if (failed) |e| {
            try out.print("| {s} | 失败：{t} | | |\n", .{ m.label, e });
            // 把文件恢复成 a*：两种名字都试一遍
            for (names_a, names_b) |a, b| _ = nt.renameAt(dir, b, a);
        } else {
            if (mi == 0) zfe_ms = best;
            try out.print("| {s} | {d:.1} ms | {d:.1} µs | {d:.2}× |\n", .{ m.label, best, best * 1000 / @as(f64, @floatFromInt(n)), best / zfe_ms });
        }
        try out.flush();
    }
    try out.print("\n界面里一次只改一个名字，每次都远低于一帧（16 ms），这一项主要是核对“自己写的不比系统慢”。\n", .{});
}

// ============================================================================ 4. 复制一棵目录树

const CopyFn = *const fn (std.mem.Allocator, [:0]const u16, [:0]const u16, []const u16) anyerror!void;

fn copyZfe(comptime threads: u32) CopyFn {
    return struct {
        fn f(gpa: std.mem.Allocator, src_dir: [:0]const u16, dst_dir: [:0]const u16, name: []const u16) !void {
            var stats: fastcopy.Stats = .{};
            try fastcopy.copyItems(gpa, src_dir, dst_dir, &.{name}, .{ .threads = threads }, &stats);
            if (stats.failed.load(.monotonic) != 0) {
                std.debug.print("zfe 复制有 {d} 个失败，第一个：{?d}\n", .{ stats.failed.load(.monotonic), stats.firstError() });
                return error.CopyFailed;
            }
        }
    }.f;
}

/// 常见写法：FindFirstFileExW 递归 + CopyFileExW，单线程。
fn copyWin32(gpa: std.mem.Allocator, src_dir: [:0]const u16, dst_dir: [:0]const u16, name: []const u16) !void {
    _ = gpa;
    var a: PathBuf = .{};
    _ = a.set(src_dir);
    a.push(name);
    var b: PathBuf = .{};
    _ = b.set(dst_dir);
    b.push(name);
    try copyWin32Rec(&a, &b);
}

fn copyWin32Rec(a: *PathBuf, b: *PathBuf) !void {
    if (!win32.CreateDirectoryW(b.z(), null).toBool()) return error.MkdirFailed;
    const sa = a.len;
    const sb = b.len;
    a.push(L("*"));
    var fd: win32.WIN32_FIND_DATAW = undefined;
    const h = win32.FindFirstFileExW(a.z(), win32.FindExInfoBasic, &fd, win32.FindExSearchNameMatch, null, win32.FIND_FIRST_EX_LARGE_FETCH);
    a.len = sa;
    a.buf[sa] = 0;
    if (h == win32.INVALID_HANDLE_VALUE) return error.FindFailed;
    defer _ = win32.FindClose(h);
    while (true) {
        const name = std.mem.sliceTo(&fd.cFileName, 0);
        if (!(name.len == 1 and name[0] == '.') and !(name.len == 2 and name[0] == '.' and name[1] == '.')) {
            a.push(name);
            b.push(name);
            if (fd.dwFileAttributes & 0x10 != 0) {
                try copyWin32Rec(a, b);
            } else if (!win32.CopyFileExW(a.z(), b.z(), null, null, null, win32.COPY_FILE_FAIL_IF_EXISTS).toBool()) {
                return error.CopyFailed;
            }
            a.len = sa;
            a.buf[sa] = 0;
            b.len = sb;
            b.buf[sb] = 0;
        }
        if (!win32.FindNextFileW(h, &fd).toBool()) break;
    }
}

fn copySHFileOperation(gpa: std.mem.Allocator, src_dir: [:0]const u16, dst_dir: [:0]const u16, name: []const u16) !void {
    _ = gpa;
    var a: PathBuf = .{};
    _ = a.set(src_dir);
    a.push(name);
    a.buf[a.len + 1] = 0;
    var b: PathBuf = .{};
    _ = b.set(dst_dir);
    b.buf[b.len + 1] = 0;
    var op: shell.SHFILEOPSTRUCTW = .{ .wFunc = shell.FO_COPY, .pFrom = &a.buf, .pTo = &b.buf, .fFlags = shell.FOF_NO_UI };
    const rc = shell.SHFileOperationW(&op);
    if (rc != 0) {
        std.debug.print("SHFileOperationW 复制返回 0x{x}\n", .{rc});
        return error.ShellFailed;
    }
}

/// 资源管理器粘贴走的路径。
fn copyIFileOperation(gpa: std.mem.Allocator, src_dir: [:0]const u16, dst_dir: [:0]const u16, name: []const u16) !void {
    _ = gpa;
    var a: PathBuf = .{};
    _ = a.set(src_dir);
    a.push(name);
    const op = try shell.IFileOperation.create();
    defer op.release();
    try op.setOperationFlags(shell.FOF_NO_UI);
    const item = try shell.IShellItem.fromPath(a.z());
    defer item.release();
    const dest = try shell.IShellItem.fromPath(dst_dir);
    defer dest.release();
    try op.copyItem(item, dest);
    try op.performOperations();
    if (op.anyOperationsAborted()) return error.Aborted;
}

fn benchCopyTree(gpa: std.mem.Allocator, base: [:0]const u16, scale: u32) !void {
    const shape: Shape = .{ .dirs = 20 * scale, .subs = 5, .files = 50 };
    const methods = [_]struct { label: []const u8, f: CopyFn }{
        .{ .label = "**zfe 并行（每个文件 CopyFile2）**", .f = copyZfe(0) },
        .{ .label = "zfe 单线程（每个文件 CopyFile2）", .f = copyZfe(1) },
        .{ .label = "FindFirstFileExW + CopyFileExW 递归", .f = copyWin32 },
        .{ .label = "SHFileOperationW（FO_COPY，无界面）", .f = copySHFileOperation },
        .{ .label = "IFileOperation::CopyItem（资源管理器粘贴）", .f = copyIFileOperation },
    };
    var src: PathBuf = .{};
    _ = src.set(base);
    src.pushAscii("copysrc", .{});
    var ntb: [4200]u16 = undefined;
    nt.close(try ntCreateDir(null, toNt(&ntb, src.slice())));
    var tree: PathBuf = .{};
    _ = tree.set(src.slice());
    tree.pushAscii("tree", .{});
    try makeTree(tree.slice(), shape);

    try out.print("\n### 4. 复制一棵目录树（{d} 个 1 KiB 文件，{d} 个文件夹，同一个盘内）\n\n", .{ shape.total(), shape.dirs * (shape.subs + 1) + 1 });
    try out.print("| 做法 | 最好一轮 | 每秒文件数 | 相对 zfe |\n|---|---:|---:|---:|\n", .{});
    try out.flush();

    var zfe_ms: f64 = 0;
    for (methods, 0..) |m, mi| {
        var best: f64 = std.math.inf(f64);
        var failed: ?anyerror = null;
        for (0..2) |r| {
            var dst: PathBuf = .{};
            _ = dst.set(base);
            dst.pushAscii("copydst-{d}-{d}", .{ mi, r });
            nt.close(try ntCreateDir(null, toNt(&ntb, dst.slice())));
            const t0 = qpc();
            m.f(gpa, src.z(), dst.z(), L("tree")) catch |e| {
                failed = e;
            };
            const ms = msSince(t0);
            var check: PathBuf = .{};
            _ = check.set(dst.slice());
            check.pushAscii("tree\\d{d}\\s4\\f49.txt", .{shape.dirs - 1});
            if (failed == null and !exists(check.z())) failed = error.Incomplete;
            cleanup(gpa, dst.z());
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
    cleanup(gpa, src.z());
    try out.print("\n“相对 zfe” = 该做法耗时 ÷ zfe 并行耗时（大于 1 表示比 zfe 慢）。\n", .{});
}

// ============================================================================ 5. 复制一个大文件

const BigFn = *const fn ([:0]const u16, [:0]const u16) anyerror!void;

fn bigCopyFile2(comptime flags: u32) BigFn {
    return struct {
        fn f(a: [:0]const u16, b: [:0]const u16) !void {
            const p: win32.COPYFILE2_EXTENDED_PARAMETERS = .{ .dwCopyFlags = flags };
            const hr = win32.CopyFile2(a, b, &p);
            if (hr < 0) {
                std.debug.print("CopyFile2 返回 0x{x}\n", .{@as(u32, @bitCast(hr))});
                return error.CopyFailed;
            }
        }
    }.f;
}

fn bigCopyFileEx(a: [:0]const u16, b: [:0]const u16) !void {
    if (!win32.CopyFileExW(a, b, null, null, null, 0).toBool()) return error.CopyFailed;
}

/// 自己读写：4 MiB 一块，ReadFile → WriteFile，顺序扫描提示。
fn bigReadWrite(a: [:0]const u16, b: [:0]const u16) !void {
    const hin = win32.CreateFileW(a, win32.GENERIC_READ, 1, null, win32.OPEN_EXISTING, win32.FILE_FLAG_SEQUENTIAL_SCAN, null);
    if (hin == win32.INVALID_HANDLE_VALUE) return error.OpenFailed;
    defer _ = windows.CloseHandle(hin);
    const hout = win32.CreateFileW(b, win32.GENERIC_WRITE, 0, null, win32.CREATE_ALWAYS, win32.FILE_FLAG_SEQUENTIAL_SCAN, null);
    if (hout == win32.INVALID_HANDLE_VALUE) return error.OpenFailed;
    defer _ = windows.CloseHandle(hout);
    const buf = try std.heap.page_allocator.alloc(u8, 4 << 20);
    defer std.heap.page_allocator.free(buf);
    while (true) {
        var got: u32 = 0;
        if (!win32.ReadFile(hin, buf.ptr, @intCast(buf.len), &got, null).toBool()) return error.ReadFailed;
        if (got == 0) break;
        var put: u32 = 0;
        if (!win32.WriteFile(hout, buf.ptr, got, &put, null).toBool() or put != got) return error.WriteFailed;
    }
}

fn bigIFileOperation(a: [:0]const u16, b: [:0]const u16) !void {
    const dir = core.path.parent(b).?;
    var d: PathBuf = .{};
    _ = d.set(dir);
    const name = b[dir.len + 1 ..];
    var nb: [64]u16 = undefined;
    @memcpy(nb[0..name.len], name);
    nb[name.len] = 0;
    const op = try shell.IFileOperation.create();
    defer op.release();
    try op.setOperationFlags(shell.FOF_NO_UI);
    const item = try shell.IShellItem.fromPath(a);
    defer item.release();
    const dest = try shell.IShellItem.fromPath(d.z());
    defer dest.release();
    try op.copyItemAs(item, dest, nb[0..name.len :0]);
    try op.performOperations();
    if (op.anyOperationsAborted()) return error.Aborted;
}

fn benchCopyBig(gpa: std.mem.Allocator, base: [:0]const u16, scale: u32) !void {
    _ = gpa;
    const mib: u32 = 256 * scale;
    var src: PathBuf = .{};
    _ = src.set(base);
    src.pushAscii("big.bin", .{});
    {
        const h = win32.CreateFileW(src.z(), win32.GENERIC_WRITE, 0, null, win32.CREATE_ALWAYS, 0, null);
        if (h == win32.INVALID_HANDLE_VALUE) return error.CreateFailed;
        defer _ = windows.CloseHandle(h);
        const chunk = try std.heap.page_allocator.alloc(u8, 1 << 20);
        defer std.heap.page_allocator.free(chunk);
        // 不可压缩的内容，免得透明压缩之类的东西干扰
        var rng = std.Random.DefaultPrng.init(42);
        for (0..mib) |_| {
            rng.random().bytes(chunk);
            var put: u32 = 0;
            _ = win32.WriteFile(h, chunk.ptr, @intCast(chunk.len), &put, null);
        }
    }
    defer _ = win32.DeleteFileW(src.z());

    const methods = [_]struct { label: []const u8, f: BigFn }{
        .{ .label = "**CopyFile2（zfe 采用）**", .f = bigCopyFile2(0) },
        .{ .label = "CopyFile2 + COPY_FILE_NO_BUFFERING", .f = bigCopyFile2(win32.COPY_FILE_NO_BUFFERING) },
        .{ .label = "CopyFileExW", .f = bigCopyFileEx },
        .{ .label = "自己读写（4 MiB 块，ReadFile/WriteFile）", .f = bigReadWrite },
        .{ .label = "IFileOperation（资源管理器粘贴）", .f = bigIFileOperation },
    };
    try out.print("\n### 5. 复制一个 {d} MiB 的文件（同一个盘内）\n\n", .{mib});
    try out.print("| 做法 | 最好一轮 | 吞吐 | 相对 CopyFile2 |\n|---|---:|---:|---:|\n", .{});
    try out.flush();
    var ref_ms: f64 = 0;
    for (methods, 0..) |m, mi| {
        var best: f64 = std.math.inf(f64);
        var failed: ?anyerror = null;
        for (0..3) |r| {
            var dst: PathBuf = .{};
            _ = dst.set(base);
            dst.pushAscii("big-{d}-{d}.bin", .{ mi, r });
            const t0 = qpc();
            m.f(src.z(), dst.z()) catch |e| {
                failed = e;
            };
            const ms = msSince(t0);
            _ = win32.DeleteFileW(dst.z());
            if (failed != null) break;
            best = @min(best, ms);
        }
        if (failed) |e| {
            try out.print("| {s} | 失败：{t} | | |\n", .{ m.label, e });
        } else {
            if (mi == 0) ref_ms = best;
            try out.print("| {s} | {d:.0} ms | {d:.0} MiB/s | {d:.2}× |\n", .{ m.label, best, @as(f64, @floatFromInt(mib)) / (best / 1000), best / ref_ms });
        }
        try out.flush();
    }
    try out.print("\n大文件瓶颈在磁盘本身，各做法差距小；zfe 单文件用 CopyFile2，是因为它还会走服务器端复制、ODX 卸载和 ReFS 块克隆。\n", .{});
}

// ============================================================================ 6. 同一个盘里移动（剪切 + 粘贴）

const MoveFn = *const fn (std.mem.Allocator, [:0]const u16, nt.HANDLE, [:0]const u16, nt.HANDLE, []const []const u16) anyerror!void;

/// 目录句柄做根打开文件，再用 FileRenameInformation 把它挂到目标目录句柄下（不解析完整路径）。
fn moveNt(gpa: std.mem.Allocator, a_path: [:0]const u16, a: nt.HANDLE, b_path: [:0]const u16, b: nt.HANDLE, names: []const []const u16) !void {
    _ = gpa;
    _ = a_path;
    _ = b_path;
    for (names) |name| {
        const h = switch (nt.open(a, name, .{ .STANDARD = .{ .RIGHTS = .{ .DELETE = true } } }, .OPEN, .{ .no_follow = true, .backup = true }, .{})) {
            .ok => |h| h,
            .err => |e| {
                std.debug.print("NT 打开失败：{t}\n", .{e});
                return error.MoveFailed;
            },
        };
        defer nt.close(h);
        const rc = nt.rename(h, b, name, false);
        if (rc != .SUCCESS) {
            std.debug.print("NT 移动失败：{t}\n", .{rc});
            return error.MoveFailed;
        }
    }
}

/// zfe 剪切粘贴（同一个卷）用的做法：逐个 MoveFileExW，不带 COPY_ALLOWED，跨卷时失败而不是偷偷复制。
fn moveMoveFileEx(gpa: std.mem.Allocator, a_path: [:0]const u16, a: nt.HANDLE, b_path: [:0]const u16, b: nt.HANDLE, names: []const []const u16) !void {
    _ = gpa;
    _ = a;
    _ = b;
    var x: PathBuf = .{};
    var y: PathBuf = .{};
    for (names) |name| {
        _ = x.set(a_path);
        x.push(name);
        _ = y.set(b_path);
        y.push(name);
        if (!win32.MoveFileExW(x.z(), y.z(), 0).toBool()) return error.MoveFailed;
    }
}

/// 一次 SHFileOperationW(FO_MOVE)，源是全部文件（双 0 结尾的列表）。
fn moveSHFileOperation(gpa: std.mem.Allocator, a_path: [:0]const u16, a: nt.HANDLE, b_path: [:0]const u16, b: nt.HANDLE, names: []const []const u16) !void {
    _ = a;
    _ = b;
    var from: std.ArrayList(u16) = .empty;
    defer from.deinit(gpa);
    for (names) |name| {
        try from.appendSlice(gpa, a_path);
        try from.append(gpa, '\\');
        try from.appendSlice(gpa, name);
        try from.append(gpa, 0);
    }
    try from.append(gpa, 0);
    var to: PathBuf = .{};
    _ = to.set(b_path);
    to.buf[to.len + 1] = 0;
    var op: shell.SHFILEOPSTRUCTW = .{ .wFunc = shell.FO_MOVE, .pFrom = from.items.ptr, .pTo = &to.buf, .fFlags = shell.FOF_NO_UI };
    if (shell.SHFileOperationW(&op) != 0) return error.ShellFailed;
}

/// 资源管理器剪切粘贴走的路径：一个 IFileOperation，每个文件一次 MoveItem，最后一次 PerformOperations。
fn moveIFileOperation(gpa: std.mem.Allocator, a_path: [:0]const u16, a: nt.HANDLE, b_path: [:0]const u16, b: nt.HANDLE, names: []const []const u16) !void {
    _ = gpa;
    _ = a;
    _ = b;
    const op = try shell.IFileOperation.create();
    defer op.release();
    try op.setOperationFlags(shell.FOF_NO_UI);
    const dest = try shell.IShellItem.fromPath(b_path);
    defer dest.release();
    var x: PathBuf = .{};
    for (names) |name| {
        _ = x.set(a_path);
        x.push(name);
        const item = try shell.IShellItem.fromPath(x.z());
        defer item.release();
        try op.moveItem(item, dest);
    }
    try op.performOperations();
    if (op.anyOperationsAborted()) return error.Aborted;
}

fn benchMove(gpa: std.mem.Allocator, base: [:0]const u16, scale: u32) !void {
    const n: usize = 1000 * scale;
    const names = try gpa.alloc([]u16, n);
    defer gpa.free(names);
    const storage = try gpa.alloc(u16, n * 16);
    defer gpa.free(storage);
    for (0..n) |i| {
        var nb: [32]u16 = undefined;
        const s = asciiName(&nb, "m{d}.txt", .{i});
        names[i] = storage[i * 16 ..][0..s.len];
        @memcpy(names[i], s);
    }
    const methods = [_]struct { label: []const u8, f: MoveFn }{
        .{ .label = "**MoveFileExW 逐个（zfe 采用）**", .f = moveMoveFileEx },
        .{ .label = "NtSetInformationFile 相对句柄", .f = moveNt },
        .{ .label = "SHFileOperationW（FO_MOVE，一次全部）", .f = moveSHFileOperation },
        .{ .label = "IFileOperation::MoveItem（资源管理器剪切粘贴）", .f = moveIFileOperation },
    };

    try out.print("\n### 6. 同一个盘里移动（剪切 + 粘贴 {d} 个文件到另一个文件夹，来回各一遍取好的一遍）\n\n", .{n});
    try out.print("| 做法 | 总耗时 | 每个 | 相对 zfe |\n|---|---:|---:|---:|\n", .{});
    try out.flush();

    var pa: PathBuf = .{};
    _ = pa.set(base);
    pa.pushAscii("moveA", .{});
    var pb: PathBuf = .{};
    _ = pb.set(base);
    pb.pushAscii("moveB", .{});
    var ntb: [4200]u16 = undefined;
    const ha = try ntCreateDir(null, toNt(&ntb, pa.slice()));
    defer nt.close(ha);
    const hb = try ntCreateDir(null, toNt(&ntb, pb.slice()));
    defer nt.close(hb);
    for (names) |s| try ntCreateFile(ha, s, false);

    var zfe_ms: f64 = 0;
    for (methods, 0..) |m, mi| {
        var best: f64 = std.math.inf(f64);
        var failed: ?anyerror = null;
        for (0..2) |_| {
            var t0 = qpc();
            m.f(gpa, pa.z(), ha, pb.z(), hb, names) catch |e| {
                failed = e;
            };
            if (failed != null) break;
            best = @min(best, msSince(t0));
            t0 = qpc();
            m.f(gpa, pb.z(), hb, pa.z(), ha, names) catch |e| {
                failed = e;
            };
            if (failed != null) break;
            best = @min(best, msSince(t0));
        }
        if (failed) |e| {
            try out.print("| {s} | 失败：{t} | | |\n", .{ m.label, e });
            // 把文件都挪回 A
            var x: PathBuf = .{};
            var y: PathBuf = .{};
            for (names) |s| {
                _ = x.set(pb.z());
                x.push(s);
                _ = y.set(pa.z());
                y.push(s);
                _ = win32.MoveFileExW(x.z(), y.z(), 0);
            }
        } else {
            if (mi == 0) zfe_ms = best;
            try out.print("| {s} | {d:.1} ms | {d:.1} µs | {d:.2}× |\n", .{ m.label, best, best * 1000 / @as(f64, @floatFromInt(n)), best / zfe_ms });
        }
        try out.flush();
    }
    try out.print("\n同一个卷里移动只是改目录项，不复制数据。资源管理器（IFileOperation）每个文件都要过一遍 Shell 命名空间和复制引擎。\n", .{});
}

// ============================================================================ 7. 系统图标

const IconFile = struct { path: [:0]const u16, name: []const u16, attrs: u32 };
const IconFn = *const fn (gpa: std.mem.Allocator, files: []const IconFile) anyerror!usize;

fn iconReq(gpa: std.mem.Allocator, key: []const u8, ask: icons.Ask, use_attrs: bool, attrs: u32) !icons.Request {
    return .{
        .gen = 1,
        .key = try gpa.dupe(u8, key),
        .path = try icons.requestPath(gpa, ask),
        .attrs = attrs,
        .use_attrs = use_attrs,
        .px = 16,
    };
}

fn freeResult(gpa: std.mem.Allocator, r: icons.Result) void {
    gpa.free(r.key);
    if (r.image) |img| gpa.free(img.pixels);
}

/// zfe：按扩展名缓存，只有 exe/lnk/ico 等按文件取；同一个序号的像素只取一次。和界面里的后台线程走同一段代码。
fn iconsZfe(gpa: std.mem.Allocator, files: []const IconFile) !usize {
    var w: icons.Worker = .{ .gpa = gpa };
    defer w.deinit();
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    defer {
        var it = seen.keyIterator();
        while (it.next()) |k| gpa.free(k.*);
        seen.deinit(gpa);
    }
    var calls: usize = 0;
    var ebuf: [core.filetype.icon_ext_max]u16 = undefined;
    var kb: std.ArrayList(u8) = .empty;
    defer kb.deinit(gpa);
    for (files) |f| {
        const dir = f.path[0 .. f.path.len - f.name.len - 1];
        const ask: icons.Ask = switch (core.filetype.iconKey(&ebuf, f.name)) {
            .per_file => .{ .kind = .file, .id = f.name, .dir = dir, .attrs = f.attrs },
            .ext => |e| .{ .kind = .ext, .id = e },
        };
        kb.clearRetainingCapacity();
        try kb.append(gpa, @backingInt(ask.kind));
        if (ask.kind == .file) try kb.appendSlice(gpa, std.mem.sliceAsBytes(f.path)) else try kb.appendSlice(gpa, std.mem.sliceAsBytes(ask.id));
        const gop = try seen.getOrPut(gpa, kb.items);
        if (gop.found_existing) continue;
        gop.key_ptr.* = try gpa.dupe(u8, kb.items);
        calls += 1;
        const req = try iconReq(gpa, kb.items, ask, ask.kind == .ext, if (ask.kind == .ext) win32.FILE_ATTRIBUTE_NORMAL else f.attrs);
        freeResult(gpa, w.handle(req));
    }
    return calls;
}

/// 每个文件都调用 SHGetFileInfo(SYSICONINDEX)，同一个序号的像素只取一次（Explorer++ 的做法）。
fn iconsPerFileIndex(gpa: std.mem.Allocator, files: []const IconFile) !usize {
    var w: icons.Worker = .{ .gpa = gpa };
    defer w.deinit();
    for (files) |f| {
        const dir = f.path[0 .. f.path.len - f.name.len - 1];
        const req = try iconReq(gpa, "p", .{ .kind = .file, .id = f.name, .dir = dir }, false, f.attrs);
        freeResult(gpa, w.handle(req));
    }
    return files.len;
}

/// 每个文件都要一个 HICON（SHGFI_ICON | SHGFI_SMALLICON），用完销毁：很多简单实现的写法。
fn iconsPerFileHicon(gpa: std.mem.Allocator, files: []const IconFile) !usize {
    _ = gpa;
    for (files) |f| {
        var info: win32.SHFILEINFOW = .{};
        if (win32.SHGetFileInfoW(f.path.ptr, f.attrs, &info, @sizeOf(win32.SHFILEINFOW), win32.SHGFI_ICON | win32.SHGFI_SMALLICON) == 0) return error.SHGetFileInfoFailed;
        if (info.hIcon) |h| _ = win32.DestroyIcon(h);
    }
    return files.len;
}

const IID_IShellItemImageFactory: com.GUID = .{
    .Data1 = 0xbcc18b79,
    .Data2 = 0xba16,
    .Data3 = 0x442f,
    .Data4 = .{ 0x80, 0xc4, 0x8a, 0x59, 0xc3, 0x0c, 0x46, 0x3b },
};
const SIIGBF_ICONONLY = 0x4;
const SIZE = extern struct { cx: i32, cy: i32 };

/// IShellItemImageFactory::GetImage(16×16, ICONONLY)：Shell 新接口，每个文件一个 HBITMAP。
fn iconsImageFactory(gpa: std.mem.Allocator, files: []const IconFile) !usize {
    _ = gpa;
    for (files) |f| {
        var obj: ?*anyopaque = null;
        try com.check(shell.SHCreateItemFromParsingName(f.path.ptr, null, &IID_IShellItemImageFactory, &obj));
        const fac = obj.?;
        defer com.release(fac);
        var hbmp: ?*anyopaque = null;
        // GetImage 是槽位 3（IUnknown 之后），SIZE 按值传递
        try com.check(com.call(fn (*anyopaque, SIZE, u32, *?*anyopaque) callconv(.winapi) com.HRESULT, fac, 3, .{ SIZE{ .cx = 16, .cy = 16 }, @as(u32, SIIGBF_ICONONLY), &hbmp }));
        if (hbmp) |b| _ = win32.DeleteObject(b);
    }
    return files.len;
}

fn benchIcons(gpa: std.mem.Allocator, scale: u32) !void {
    var sys_buf: [300]u16 = undefined;
    const sl = win32.GetSystemDirectoryW(&sys_buf, sys_buf.len);
    if (sl == 0 or sl >= sys_buf.len - 1) return;
    sys_buf[sl] = 0;
    const sys: [:0]const u16 = sys_buf[0..sl :0];

    var list: core.entries.List = .{};
    defer list.deinit(gpa);
    try enumNt(gpa, sys, &list);
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var files: std.ArrayList(IconFile) = .empty;
    const limit: usize = 2000 * scale;
    var per_file: usize = 0;
    var ebuf: [core.filetype.icon_ext_max]u16 = undefined;
    const attrs = list.items.items(.attrs);
    for (0..list.len()) |i| {
        if (attrs[i].DIRECTORY) continue;
        const name = list.name(@intCast(i));
        const path = try std.mem.concatWithSentinel(arena, u16, &.{ sys, L("\\"), name }, 0);
        try files.append(arena, .{ .path = path, .name = path[path.len - name.len ..], .attrs = @bitCast(attrs[i]) });
        if (core.filetype.iconKey(&ebuf, name) == .per_file) per_file += 1;
        if (files.items.len == limit) break;
    }

    const methods = [_]struct { label: []const u8, f: IconFn }{
        .{ .label = "**按扩展名缓存，exe/lnk/ico 按文件（zfe 采用）**", .f = iconsZfe },
        .{ .label = "每个文件 SHGetFileInfo(SYSICONINDEX)", .f = iconsPerFileIndex },
        .{ .label = "每个文件 SHGetFileInfo(SHGFI_ICON)", .f = iconsPerFileHicon },
        .{ .label = "每个文件 IShellItemImageFactory::GetImage", .f = iconsImageFactory },
    };
    try out.print("\n### 7. 取一屏又一屏的文件图标（System32 里前 {d} 个文件，其中 {d} 个 exe 等需按文件取）\n\n", .{ files.items.len, per_file });
    try out.print("| 做法 | 总耗时 | 每个文件 | Shell 调用次数 | 相对 zfe |\n|---|---:|---:|---:|---:|\n", .{});
    try out.flush();

    var zfe_ms: f64 = 0;
    for (methods, 0..) |m, mi| {
        var best: f64 = std.math.inf(f64);
        var calls: usize = 0;
        var failed: ?anyerror = null;
        for (0..2) |_| {
            const t0 = qpc();
            calls = m.f(gpa, files.items) catch |e| {
                failed = e;
                break;
            };
            best = @min(best, msSince(t0));
        }
        if (failed) |e| {
            try out.print("| {s} | 失败：{t} | | | |\n", .{ m.label, e });
        } else {
            if (mi == 0) zfe_ms = best;
            try out.print("| {s} | {d:.1} ms | {d:.1} µs | {d} | {d:.2}× |\n", .{ m.label, best, best * 1000 / @as(f64, @floatFromInt(files.items.len)), calls, best / zfe_ms });
        }
        try out.flush();
    }
    try out.print("\n两轮取好的一轮，系统图像列表已经热了。zfe 的数字包含把图标转成 Direct2D 能用的预乘像素；另外三种只取到 HICON / HBITMAP 序号为止，还没画。\n", .{});
}

// ============================================================================ 8. 递归搜索文件名

const SearchFn = *const fn (gpa: std.mem.Allocator, root: [:0]const u16, m: *const core.search.Matcher) anyerror!usize;

fn searchZfe(comptime threads: u32) SearchFn {
    return struct {
        fn f(gpa: std.mem.Allocator, root: [:0]const u16, m: *const core.search.Matcher) !usize {
            var ntb: [4200]u16 = undefined;
            var sink: search.Sink = .{ .hwnd = null, .msg = 0, .gen = 0 };
            defer sink.batch.deinit(gpa);
            var never: std.atomic.Value(u32) = .init(0);
            try search.run(gpa, toNt(&ntb, root), m, &sink, .{ .current = &never, .mine = 0 }, threads);
            return sink.batch.len();
        }
    }.f;
}

/// 传统写法：FindFirstFileExW（Basic + LARGE_FETCH，已经是 Win32 最快的组合）逐层递归，单线程。
fn searchFind(gpa: std.mem.Allocator, root: [:0]const u16, m: *const core.search.Matcher) !usize {
    var pb: PathBuf = .{};
    _ = pb.set(root);
    var found: usize = 0;
    try searchFindRec(gpa, &pb, m, &found);
    return found;
}

fn searchFindRec(gpa: std.mem.Allocator, pb: *PathBuf, m: *const core.search.Matcher, found: *usize) !void {
    const base = pb.len;
    pb.push(L("*"));
    var fd: win32.WIN32_FIND_DATAW = undefined;
    const h = win32.FindFirstFileExW(pb.z(), win32.FindExInfoBasic, &fd, win32.FindExSearchNameMatch, null, win32.FIND_FIRST_EX_LARGE_FETCH);
    pb.len = base;
    pb.buf[base] = 0;
    if (h == win32.INVALID_HANDLE_VALUE) return;
    defer _ = win32.FindClose(h);
    while (true) {
        const name = std.mem.sliceTo(&fd.cFileName, 0);
        if (!(name.len == 1 and name[0] == '.') and !(name.len == 2 and name[0] == '.' and name[1] == '.')) {
            if (m.matches(name)) found.* += 1;
            const attrs: windows.FILE.ATTRIBUTE = @bitCast(fd.dwFileAttributes);
            if (attrs.DIRECTORY and !attrs.REPARSE_POINT and pb.len + name.len + 2 < pb.buf.len) {
                pb.push(name);
                try searchFindRec(gpa, pb, m, found);
                pb.len = base;
                pb.buf[base] = 0;
            }
        }
        if (!win32.FindNextFileW(h, &fd).toBool()) break;
    }
}

fn benchSearch(gpa: std.mem.Allocator) !void {
    var win_buf: [300]u16 = undefined;
    const sl = win32.GetSystemDirectoryW(&win_buf, win_buf.len);
    if (sl < 4) return;
    // C:\Windows\System32 → C:\Windows
    const cut = std.mem.lastIndexOfScalar(u16, win_buf[0..sl], '\\') orelse return;
    win_buf[cut] = 0;
    const root: [:0]const u16 = win_buf[0..cut :0];

    const queries = [_][]const u16{ L("*.dll"), L("config") };
    const methods = [_]struct { label: []const u8, f: SearchFn }{
        .{ .label = "**NT 枚举 + 多线程（zfe 采用）**", .f = searchZfe(0) },
        .{ .label = "NT 枚举，单线程", .f = searchZfe(1) },
        .{ .label = "FindFirstFileExW 递归（Basic + LARGE_FETCH）", .f = searchFind },
    };
    try out.print("\n### 8. 在 C:\\Windows 里递归搜索文件名（不用索引，不进入目录联接）\n\n", .{});
    try out.print("| 查询 | 做法 | 耗时 | 命中 | 相对 zfe |\n|---|---|---:|---:|---:|\n", .{});
    try out.flush();
    for (queries) |q| {
        var m = (try core.search.Matcher.init(gpa, q)).?;
        defer m.deinit(gpa);
        var zfe_ms: f64 = 0;
        for (methods, 0..) |meth, mi| {
            var best: f64 = std.math.inf(f64);
            var hits: usize = 0;
            var failed: ?anyerror = null;
            for (0..2) |_| {
                const t0 = qpc();
                hits = meth.f(gpa, root, &m) catch |e| {
                    failed = e;
                    break;
                };
                best = @min(best, msSince(t0));
            }
            if (failed) |e| {
                try out.print("| `{f}` | {s} | 失败：{t} | | |\n", .{ std.unicode.fmtUtf16Le(q), meth.label, e });
            } else {
                if (mi == 0) zfe_ms = best;
                try out.print("| `{f}` | {s} | {d:.0} ms | {d} | {d:.2}× |\n", .{ std.unicode.fmtUtf16Le(q), meth.label, best, hits, best / zfe_ms });
            }
            try out.flush();
        }
    }
    try out.print("\n两轮取好的一轮（目录缓存已热）。资源管理器的搜索在有索引的位置查 Windows Search 数据库，没有索引时逐个文件夹枚举 Shell 命名空间（单个文件夹的枚举对比见第 1 节）；zfe 计划用 MFT/USN 建自己的索引（第 4 阶段）。\n", .{});
}

// ============================================================================ 9. 图标视图的缩略图

/// 写一张 256×192 的 24 位 BMP（Windows 自带 BMP 缩略图处理程序）。
fn writeBmp(parent: nt.HANDLE, name: []const u16, seed: usize) !void {
    const w = 256;
    const h = 192;
    const stride = w * 3;
    const size = 54 + stride * h;
    var buf: [size]u8 = undefined;
    @memset(buf[0..54], 0);
    buf[0] = 'B';
    buf[1] = 'M';
    std.mem.writeInt(u32, buf[2..6], size, .little);
    std.mem.writeInt(u32, buf[10..14], 54, .little);
    std.mem.writeInt(u32, buf[14..18], 40, .little);
    std.mem.writeInt(i32, buf[18..22], w, .little);
    std.mem.writeInt(i32, buf[22..26], h, .little);
    std.mem.writeInt(u16, buf[26..28], 1, .little);
    std.mem.writeInt(u16, buf[28..30], 24, .little);
    for (0..h) |y| for (0..w) |x| {
        const o = 54 + y * stride + x * 3;
        buf[o] = @truncate(x +% seed * 37);
        buf[o + 1] = @truncate(y +% seed * 11);
        buf[o + 2] = @truncate((x ^ y) +% seed);
    };
    try writeBytes(parent, name, &buf);
}

fn writeBytes(parent: nt.HANDLE, name: []const u16, bytes: []const u8) !void {
    const hf = switch (nt.open(parent, name, .{ .SPECIFIC = .{ .FILE = .{ .WRITE_DATA = true } } }, .CREATE, .{ .non_dir = true }, .{ .NORMAL = true })) {
        .ok => |hh| hh,
        .err => return error.CreateFailed,
    };
    defer nt.close(hf);
    var written: u32 = 0;
    _ = win32.WriteFile(hf, bytes.ptr, @intCast(bytes.len), &written, null);
}

const ThumbFn = *const fn (gpa: std.mem.Allocator, files: []const IconFile, px: u32) anyerror!usize;

/// zfe（grid.zig + icons.zig 的做法）：只取缩略图（THUMBNAILONLY），同一扩展名接连 3 个取不到就不再试，
/// 改用按扩展名缓存的系统大图标。和界面里的后台线程走同一段代码，包括转成预乘像素。
fn thumbsZfe(gpa: std.mem.Allocator, files: []const IconFile, px: u32) !usize {
    var w: icons.Worker = .{ .gpa = gpa };
    defer w.deinit();
    const Stat = struct { fails: u8 = 0, ok: bool = false };
    var stats: std.AutoHashMapUnmanaged(u64, Stat) = .empty;
    defer stats.deinit(gpa);
    var ext_seen: std.StringHashMapUnmanaged(void) = .empty;
    defer {
        var it = ext_seen.keyIterator();
        while (it.next()) |k| gpa.free(k.*);
        ext_seen.deinit(gpa);
    }
    var calls: usize = 0;
    var ebuf: [core.filetype.icon_ext_max]u16 = undefined;
    for (files) |f| {
        const dir = f.path[0 .. f.path.len - f.name.len - 1];
        const eh = icons.extHash(f.name);
        const st = (try stats.getOrPut(gpa, eh));
        if (!st.found_existing) st.value_ptr.* = .{};
        if (st.value_ptr.ok or st.value_ptr.fails < 3) {
            calls += 1;
            var req = try iconReq(gpa, "t", .{ .kind = .thumb, .id = f.name, .dir = dir }, false, 0);
            req.px = px;
            req.thumb = true;
            req.ext_hash = eh;
            const r = w.handle(req);
            defer freeResult(gpa, r);
            if (r.index >= 0) {
                st.value_ptr.ok = true;
                continue;
            }
            st.value_ptr.fails +|= 1;
        }
        // 没有缩略图：按扩展名的系统大图标，每个扩展名只取一次
        const ext = switch (core.filetype.iconKey(&ebuf, f.name)) {
            .ext => |e| e,
            .per_file => f.name,
        };
        const key = std.mem.sliceAsBytes(ext);
        if (ext_seen.contains(key)) continue;
        try ext_seen.put(gpa, try gpa.dupe(u8, key), {});
        calls += 1;
        var req = try iconReq(gpa, key, .{ .kind = .ext, .id = ext }, true, win32.FILE_ATTRIBUTE_NORMAL);
        req.px = px;
        freeResult(gpa, w.handle(req));
    }
    return calls;
}

/// 资源管理器大图标视图的做法：每个文件 IShellItemImageFactory::GetImage（有缩略图给缩略图，没有给图标）。
/// 只取到 HBITMAP 为止，没转像素。
fn thumbsPerFile(gpa: std.mem.Allocator, files: []const IconFile, px: u32) !usize {
    _ = gpa;
    for (files) |f| {
        if (shell.getImage(f.path.ptr, @intCast(px), shell.SIIGBF_RESIZETOFIT)) |b| _ = win32.DeleteObject(@ptrCast(b));
    }
    return files.len;
}

fn benchThumbs(gpa: std.mem.Allocator, base: [:0]const u16, scale: u32) !void {
    var dir: PathBuf = .{};
    _ = dir.set(base);
    dir.push(L("thumbs"));
    const n_img: usize = 150 * scale;
    const n_other: usize = 850 * scale;
    {
        var ntb: [4200]u16 = undefined;
        const h = try ntCreateDir(null, toNt(&ntb, dir.slice()));
        defer nt.close(h);
        var nb: [32]u16 = undefined;
        for (0..n_img) |k| try writeBmp(h, asciiName(&nb, "photo{d:0>5}.bmp", .{k}), k);
        const exts = [_][]const u8{ "txt", "log", "dat", "json", "md" };
        for (0..n_other) |k| {
            const name = switch (k % exts.len) {
                inline 0...exts.len - 1 => |i| asciiName(&nb, "doc{d:0>5}." ++ exts[i], .{k}),
                else => unreachable,
            };
            try ntCreateFile(h, name, false);
        }
    }

    var list: core.entries.List = .{};
    defer list.deinit(gpa);
    try enumNt(gpa, dir.z(), &list);
    try list.sort(gpa, .name, .asc);
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var files: std.ArrayList(IconFile) = .empty;
    for (list.order.items) |i| {
        const name = list.name(i);
        const path = try std.mem.concatWithSentinel(arena, u16, &.{ dir.slice(), L("\\"), name }, 0);
        try files.append(arena, .{ .path = path, .name = path[path.len - name.len ..], .attrs = win32.FILE_ATTRIBUTE_NORMAL });
    }
    // 打乱顺序：图片和文本交错（真实文件夹里扩展名是混着的）
    var prng: std.Random.DefaultPrng = .init(42);
    prng.random().shuffle(IconFile, files.items);

    const px: u32 = 96;
    // 先整体取一遍：让系统缩略图缓存（thumbcache）里都有，下面比的是“缓存已热”的情况
    _ = thumbsPerFile(gpa, files.items, px) catch {};

    const methods = [_]struct { label: []const u8, f: ThumbFn }{
        .{ .label = "**只取缩略图，取不到的扩展名改用按扩展名缓存的图标（zfe 采用）**", .f = thumbsZfe },
        .{ .label = "每个文件 IShellItemImageFactory::GetImage（资源管理器大图标视图）", .f = thumbsPerFile },
    };
    try out.print("\n### 9. 大图标视图取一整个文件夹的缩略图（{d} 张 BMP + {d} 个文本类文件，96 px）\n\n", .{ n_img, n_other });
    try out.print("| 做法 | 总耗时 | 每个文件 | Shell 调用次数 | 相对 zfe |\n|---|---:|---:|---:|---:|\n", .{});
    try out.flush();
    var zfe_ms: f64 = 0;
    for (methods, 0..) |m, mi| {
        var best: f64 = std.math.inf(f64);
        var calls: usize = 0;
        for (0..2) |_| {
            const t0 = qpc();
            calls = try m.f(gpa, files.items, px);
            best = @min(best, msSince(t0));
        }
        if (mi == 0) zfe_ms = best;
        try out.print("| {s} | {d:.1} ms | {d:.1} µs | {d} | {d:.2}× |\n", .{ m.label, best, best * 1000 / @as(f64, @floatFromInt(files.items.len)), calls, best / zfe_ms });
        try out.flush();
    }
    try out.print("\n系统缩略图缓存已热，两轮取好的一轮。zfe 的数字包含把位图转成 Direct2D 用的预乘像素；对照组只取到 HBITMAP。界面里只为屏幕上看得见的格子取，这里是整个文件夹。\n", .{});
}

// ============================================================================ 10. 预览窗格

const PreviewTiming = struct { first: f64 = 0, rest: f64 = 0, ok: usize = 0, n: usize = 0 };

fn timeZfePreview(gpa: std.mem.Allocator, files: []const [:0]const u16) PreviewTiming {
    var t: PreviewTiming = .{ .n = files.len };
    for (files, 0..) |f, i| {
        const t0 = qpc();
        var c = preview.loadPath(gpa, f, false, 400);
        const ms = msSince(t0);
        if (c == .text or (c == .image and !c.image.icon)) t.ok += 1;
        c.deinit(gpa);
        if (i == 0) t.first = ms else t.rest += ms;
    }
    if (files.len > 1) t.rest /= @floatFromInt(files.len - 1);
    return t;
}

fn timeHandlerPreview(files: []const [:0]const u16, hwnd: win32.HWND) ?PreviewTiming {
    const clsid = prevhost.clsidFor(files[0]) orelse return null;
    var t: PreviewTiming = .{ .n = files.len };
    const r: win32.RECT = .{ .left = 0, .top = 0, .right = 400, .bottom = 500 };
    for (files, 0..) |f, i| {
        const t0 = qpc();
        const h = prevhost.open(clsid, f, hwnd, r) catch null;
        if (h) |hh| hh.release();
        const ms = msSince(t0);
        if (h != null) t.ok += 1;
        if (i == 0) t.first = ms else t.rest += ms;
    }
    if (files.len > 1) t.rest /= @floatFromInt(files.len - 1);
    return t;
}

fn benchPreview(gpa: std.mem.Allocator, base: [:0]const u16) !void {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // 文本：20 个约 20 KiB 的 UTF-8 文件（中英混排）
    var txt: std.ArrayList([:0]const u16) = .empty;
    {
        var dir: PathBuf = .{};
        _ = dir.set(base);
        dir.push(L("preview"));
        var ntb: [4200]u16 = undefined;
        const h = try ntCreateDir(null, toNt(&ntb, dir.slice()));
        defer nt.close(h);
        var body: std.ArrayList(u8) = .empty;
        for (0..400) |k| try body.print(arena, "第 {d} 行：The quick brown fox jumps over the lazy dog. 敏捷的棕色狐狸跳过了懒狗。\r\n", .{k});
        var nb: [32]u16 = undefined;
        for (0..20) |k| {
            const name = asciiName(&nb, "note{d:0>2}.txt", .{k});
            try writeBytes(h, name, body.items);
            try txt.append(arena, try std.mem.concatWithSentinel(arena, u16, &.{ dir.slice(), L("\\"), name }, 0));
        }
    }
    // BMP：第 9 节生成的前 20 张
    var bmp: std.ArrayList([:0]const u16) = .empty;
    {
        var nb: [32]u16 = undefined;
        for (0..20) |k| {
            const name = asciiName(&nb, "photo{d:0>5}.bmp", .{k});
            try bmp.append(arena, try std.mem.concatWithSentinel(arena, u16, &.{ base, L("\\thumbs\\"), name }, 0));
        }
    }
    // JPEG：系统自带的壁纸和锁屏图片
    var jpg: std.ArrayList([:0]const u16) = .empty;
    for ([_][:0]const u16{ L("C:\\Windows\\Web\\Wallpaper\\Windows"), L("C:\\Windows\\Web\\Screen"), L("C:\\Windows\\Web\\4K\\Wallpaper\\Windows") }) |d| {
        var list: core.entries.List = .{};
        defer list.deinit(gpa);
        enumNt(gpa, d, &list) catch continue;
        for (0..list.len()) |i| {
            const name = list.name(@intCast(i));
            if (name.len < 4 or !std.ascii.eqlIgnoreCase(asciiLower(name[name.len - 4 ..]), ".jpg")) continue;
            if (jpg.items.len >= 20) break;
            try jpg.append(arena, try std.mem.concatWithSentinel(arena, u16, &.{ d, L("\\"), name }, 0));
        }
    }

    const hwnd = win32.CreateWindowExW(0, L("STATIC"), L(""), 0x80000000, 0, 0, 400, 500, null, null, null, null) orelse return;
    defer _ = win32.DestroyWindow(hwnd);

    try out.print("\n### 10. 预览窗格：选中一个文件到预览就绪（400 DIP 宽）\n\n", .{});
    try out.print("| 类型 | 文件数 | zfe 自己做：第一个 / 之后平均 | 系统预览处理程序：第一个 / 之后平均 | 之后平均之比 |\n|---|---:|---:|---:|---:|\n", .{});
    try out.flush();
    const groups = [_]struct { label: []const u8, files: []const [:0]const u16 }{
        .{ .label = ".txt（UTF-8，20 KiB）", .files = txt.items },
        .{ .label = ".bmp（256×192）", .files = bmp.items },
        .{ .label = ".jpg（系统壁纸）", .files = jpg.items },
    };
    for (groups) |g| {
        if (g.files.len == 0) {
            try out.print("| {s} | 0 | 没有文件 | | |\n", .{g.label});
            continue;
        }
        const z = timeZfePreview(gpa, g.files);
        try out.print("| {s} | {d} | {d:.2} / {d:.2} ms（{d} 个成功） | ", .{ g.label, g.files.len, z.first, z.rest, z.ok });
        if (timeHandlerPreview(g.files, hwnd)) |hp| {
            try out.print("{d:.2} / {d:.2} ms（{d} 个成功） | {d:.2}× |\n", .{ hp.first, hp.rest, hp.ok, hp.rest / @max(z.rest, 0.0001) });
        } else {
            try out.print("这台机器上没注册 | |\n", .{});
        }
        try out.flush();
    }
    try out.print("\nzfe：读文件开头、判断编码、转成 UTF-16（文本），或取 400 px 缩略图并转成像素（图片）。" ++
        "系统预览处理程序：按扩展名找到资源管理器预览窗格用的处理程序，创建、初始化、SetWindow、DoPreview 到返回为止" ++
        "（第一个包括启动 prevhost.exe 代理进程；DoPreview 返回后处理程序可能还在自己的窗口里继续画，实际看到画面只会更晚）。\n", .{});
}

fn asciiLower(s: []const u16) []const u8 {
    const S = struct {
        threadlocal var buf: [8]u8 = undefined;
    };
    const n = @min(s.len, S.buf.len);
    for (s[0..n], 0..) |c, i| S.buf[i] = if (c < 0x80) std.ascii.toLower(@intCast(c)) else '?';
    return S.buf[0..n];
}

// ============================================================================ 11. 整卷索引（MFT）

fn indexBytes(ix: *const core.index.Index) usize {
    return (ix.parent.base.len + ix.meta.base.len + ix.name.base.len + ix.by_record.base.len + ix.name_off.base.len) * 4 + ix.pool.base.len;
}

/// 建好索引以后新建、删除一个文件，读 USN 日志把变化应用到索引，量“从文件出现到能搜到”的时间。
/// 搜索框每次搜索前都会做一次这样的读取，所以刚建的文件马上就能搜到。
fn benchIndexLive(gpa: std.mem.Allocator, vol: nt.HANDLE, j: mft.Journal, ix: *core.index.Index, base: [:0]const u16) !void {
    const buf = try gpa.alignedAlloc(u8, .@"8", 64 * 1024);
    defer gpa.free(buf);
    var next = j.next_usn;
    // 建索引以来的变化先读掉
    next = (try mft.applyJournal(gpa, vol, j.id, next, ix, buf)).next_usn;

    var ntb: [4200]u16 = undefined;
    const dir = ntCreateDir(null, toNt(&ntb, base)) catch return;
    defer nt.close(dir);
    const probe = L("zfe-usn-probe-7f3a.txt");
    var m = (try core.search.Matcher.init(gpa, L("zfe-usn-probe-7f3a"))).?;
    defer m.deinit(gpa);

    try out.print("\n| 实时更新 | 读日志耗时 | 读到的变化 | 之后能搜到 |\n|---|---:|---:|---|\n", .{});
    try writeBytes(dir, probe, "probe");
    var t0 = qpc();
    var r = try mft.applyJournal(gpa, vol, j.id, next, ix, buf);
    var ms = msSince(t0);
    next = r.next_usn;
    var found = try core.index.searchParallel(ix, gpa, &m, core.index.root_record, 10, 0);
    try out.print("| 新建一个文件后 | {d:.2} ms | {d} | {s} |\n", .{ ms, r.changes, if (found.len == 1) "是" else if (r.err != 0) "否（读日志出错）" else "否（搜索目录不在 C: 上？）" });
    gpa.free(found);

    switch (nt.open(dir, probe, .{ .STANDARD = .{ .RIGHTS = .{ .DELETE = true } } }, .OPEN, .{ .non_dir = true }, .{})) {
        .ok => |h| {
            _ = nt.markDelete(h, .posix);
            nt.close(h);
        },
        .err => {},
    }
    t0 = qpc();
    r = try mft.applyJournal(gpa, vol, j.id, next, ix, buf);
    ms = msSince(t0);
    found = try core.index.searchParallel(ix, gpa, &m, core.index.root_record, 10, 0);
    try out.print("| 删除它之后 | {d:.2} ms | {d} | {s} |\n", .{ ms, r.changes, if (found.len == 0) "否（已从索引去掉）" else "还在" });
    gpa.free(found);
    t0 = qpc();
    r = try mft.applyJournal(gpa, vol, j.id, r.next_usn, ix, buf);
    try out.print("| 没有变化时 | {d:.3} ms | {d} | |\n", .{ msSince(t0), r.changes });
    try out.flush();
}

fn benchIndex(gpa: std.mem.Allocator, base: [:0]const u16) !void {
    try out.print("\n### 11. 整卷文件名索引（从 MFT 读，FSCTL_ENUM_USN_DATA）和用它搜索\n\n", .{});
    const vol = switch (mft.openVolume('C')) {
        .ok => |h| h,
        .err => |e| {
            try out.print("打开卷 \\\\.\\C: 失败（Win32 错误 {d}；需要管理员权限）。\n", .{e});
            return;
        },
    };
    defer nt.close(vol);
    var high: i64 = std.math.maxInt(i64);
    var journal: ?mft.Journal = null;
    switch (mft.queryJournal(vol)) {
        .ok => |j| {
            journal = j;
            high = j.next_usn;
            try out.print("USN 日志：已启用（NextUsn {d}）。\n\n", .{j.next_usn});
        },
        .err => |e| try out.print("USN 日志：查询失败，Win32 错误 {d}（HighUsn 用最大值）。\n\n", .{e}),
    }
    const t0 = qpc();
    var b: core.index.Builder = .{};
    defer b.deinit(gpa);
    const br = try mft.build(gpa, vol, &b, high);
    var ix = try b.finish(gpa);
    defer ix.deinit(gpa);
    const build_ms = msSince(t0);
    try out.print("| 建索引 | 耗时 | 读到的记录 | 留下的条目 | DeviceIoControl 次数 | 结束时的错误码 | 内存 |\n|---|---:|---:|---:|---:|---:|---:|\n", .{});
    try out.print("| C: 整卷 | {d:.0} ms | {d} | {d} | {d} | {d} | {d:.1} MiB |\n\n", .{ build_ms, br.records, ix.len(), br.calls, br.last_error, @as(f64, @floatFromInt(indexBytes(&ix))) / (1 << 20) });
    try out.print("每条 12 字节（父下标、序号和属性、名字编号）；名字去重后 {d} 个（条目的 {d:.0}%），池子 {d:.1} MiB。\n\n", .{
        ix.name_off.len(),
        @as(f64, @floatFromInt(ix.name_off.len())) * 100 / @as(f64, @floatFromInt(@max(1, ix.len()))),
        @as(f64, @floatFromInt(ix.pool.base.len)) / (1 << 20),
    });
    try out.flush();
    if (ix.len() == 0) return;

    // C:\Windows 的记录号：限定“在这个文件夹里”的搜索，和第 8 节比
    var win_rec: ?u64 = null;
    {
        var ntb: [4200]u16 = undefined;
        const p = toNt(&ntb, L("C:\\Windows"));
        switch (nt.open(null, p, .{ .SPECIFIC = .{ .FILE = .{ .READ_ATTRIBUTES = true } } }, .OPEN, .{ .dir = true }, .{})) {
            .ok => |h| {
                defer nt.close(h);
                if (nt.fileId(h)) |id| win_rec = core.index.record(id);
            },
            .err => {},
        }
    }

    try out.print("| 查询 | 范围 | 做法 | 耗时 | 命中 |\n|---|---|---|---:|---:|\n", .{});
    var pbuf: [core.path.max_len]u16 = undefined;
    for ([_][]const u16{ L("*.dll"), L("config") }) |q| {
        var m = (try core.search.Matcher.init(gpa, q)).?;
        defer m.deinit(gpa);
        const scopes = [_]struct { label: []const u8, rec: ?u64 }{
            .{ .label = "C:\\Windows", .rec = win_rec },
            .{ .label = "C: 整卷", .rec = core.index.root_record },
        };
        for (scopes) |sc| {
            const rec = sc.rec orelse continue;
            var best: f64 = std.math.inf(f64);
            var hits: usize = 0;
            for (0..3) |_| {
                const t1 = qpc();
                const found = try core.index.searchParallel(&ix, gpa, &m, rec, std.math.maxInt(usize), 0);
                defer gpa.free(found);
                // 连同拼出完整路径（界面显示结果时要做的）
                var chars: usize = 0;
                for (found) |i| if (ix.relPath(&pbuf, i)) |rp| {
                    chars += rp.len;
                };
                std.mem.doNotOptimizeAway(chars);
                best = @min(best, msSince(t1));
                hits = found.len;
            }
            try out.print("| `{f}` | {s} | **zfe 索引，多线程，含拼路径** | {d:.1} ms | {d} |\n", .{ std.unicode.fmtUtf16Le(q), sc.label, best, hits });
            try out.flush();
        }
        // 对照：不用索引，NT 枚举 + 多线程（第 8 节的 zfe 做法）扫整个 C:
        const t2 = qpc();
        const hits2 = searchZfe(0)(gpa, L("C:\\"), &m) catch |e| {
            try out.print("| `{f}` | C: 整卷 | 不用索引：NT 枚举 + 多线程 | 失败：{t} | |\n", .{ std.unicode.fmtUtf16Le(q), e });
            continue;
        };
        try out.print("| `{f}` | C: 整卷 | 不用索引：NT 枚举 + 多线程（一轮） | {d:.0} ms | {d} |\n", .{ std.unicode.fmtUtf16Le(q), msSince(t2), hits2 });
        try out.flush();
    }
    if (journal) |j| try benchIndexLive(gpa, vol, j, &ix, base);
    try out.print("\n索引里一个文件只有一条（MFT 记录），硬链接只算一个名字；不用索引的枚举按目录项计数、不进入目录联接，" ++
        "所以两边命中数会有差别（WinSxS 里大量硬链接）。索引搜索 C:\\Windows 时按父文件夹链判断范围，不拼字符串。\n", .{});
}

/// 拼音匹配的额外开销：内存里 20 万个名字（一半带汉字），同一个 Matcher 比较
/// “词里有英文字母、名字里有汉字时再试拼音”（zfe）和只按字面匹配。
fn benchPinyin(gpa: std.mem.Allocator) !void {
    try out.print("\n### 12. 拼音搜索的开销（内存里 20 万个文件名，一半含汉字）\n\n", .{});
    const n = 200_000;
    var names: std.ArrayList(u16) = .empty;
    defer names.deinit(gpa);
    var ends = try gpa.alloc(u32, n);
    defer gpa.free(ends);
    var prng = std.Random.DefaultPrng.init(42);
    const r = prng.random();
    for (0..n) |i| {
        const len = r.intRangeAtMost(usize, 4, 16);
        for (0..len) |_| {
            const c: u16 = if (i % 2 == 0) r.intRangeAtMost(u16, 0x4E00, 0x9FA5) else r.intRangeAtMost(u16, 'a', 'z');
            try names.append(gpa, c);
        }
        try names.appendSlice(gpa, L(".txt"));
        ends[i] = @intCast(names.items.len);
    }
    try out.print("| 查询 | 做法 | 耗时 | 命中 |\n|---|---|---:|---:|\n", .{});
    for ([_][]const u16{ L("wdwj"), L("zhongguo"), L("report") }) |q| {
        var m = (try core.search.Matcher.init(gpa, q)).?;
        defer m.deinit(gpa);
        for ([_]bool{ true, false }) |py| {
            if (!py) m.terms[0].pinyin = false;
            var best: f64 = std.math.inf(f64);
            var hits: usize = 0;
            for (0..3) |_| {
                const t0 = qpc();
                var h: usize = 0;
                var start: usize = 0;
                for (ends) |e| {
                    if (m.matches(names.items[start..e])) h += 1;
                    start = e;
                }
                best = @min(best, msSince(t0));
                hits = h;
            }
            try out.print("| `{f}` | {s} | {d:.1} ms | {d} |\n", .{ std.unicode.fmtUtf16Le(q), if (py) "**字面 + 拼音（zfe）**" else "只按字面", best, hits });
        }
    }
    try out.print("\n名字是随机汉字，所以拼音命中多是巧合；这里只看多花的时间。单线程。\n", .{});
    try out.flush();
}

// ============================================================================ 13. 回收站

const IID_IShellFolder2 = com.GUID.parse("{93f2f68c-1d1b-11d3-a30e-00c04f79abd1}");
const SHELLDETAILS = extern struct { fmt: i32, cxChar: i32, str: shell.STRRET };

/// 资源管理器打开回收站时的做法：Shell 命名空间枚举，每项取名字和“原位置”“删除日期”两列的文字。
fn shellListBin() !usize {
    var pidl: ?*shell.ITEMIDLIST = null;
    try com.check(shell.SHParseDisplayName(L("::{645FF040-5081-101B-9F08-00AA002F954E}"), null, &pidl, 0, null));
    defer win32.CoTaskMemFree(pidl);
    var obj: ?*anyopaque = null;
    try com.check(shell.SHBindToObject(null, pidl.?, null, &IID_IShellFolder2, &obj));
    const sf: *shell.IShellFolder = @ptrCast(obj.?);
    defer sf.release();
    const en = sf.enumObjects(shell.SHCONTF_FOLDERS | shell.SHCONTF_NONFOLDERS | shell.SHCONTF_INCLUDEHIDDEN) catch return 0;
    defer en.release();
    var n: usize = 0;
    var batch: [64]?*shell.ITEMIDLIST = undefined;
    while (true) {
        const got = en.next(&batch);
        if (got == 0) break;
        for (batch[0..got]) |item| {
            const it = item.?;
            defer win32.CoTaskMemFree(it);
            var sr: shell.STRRET = undefined;
            sf.getDisplayNameOf(it, shell.SHGDN_INFOLDER, &sr) catch continue;
            var str: ?[*:0]u16 = null;
            if (shell.StrRetToStrW(&sr, it, &str) >= 0) win32.CoTaskMemFree(str);
            // IShellFolder2::GetDetailsOf（槽 18）：第 1 列原位置、第 2 列删除日期
            for ([_]u32{ 1, 2 }) |col| {
                var d: SHELLDETAILS = undefined;
                if (com.call(fn (*shell.IShellFolder, *const shell.ITEMIDLIST, u32, *SHELLDETAILS) callconv(.winapi) com.HRESULT, sf, 18, .{ it, col, &d }) >= 0) {
                    var s2: ?[*:0]u16 = null;
                    if (shell.StrRetToStrW(&d.str, it, &s2) >= 0) win32.CoTaskMemFree(s2);
                }
            }
            n += 1;
        }
    }
    return n;
}

/// Shell 的“还原”，照资源管理器回收站视图的做法（Raymond Chen，“Invoking commands on items in the Recycle Bin”）：
/// 枚举回收站文件夹，按“原位置”列和名字挑出要还原的条目，一次 GetUIObjectOf 拿多选的右键菜单，执行 "undelete"。
/// 名字按显示名判断（可能不带扩展名）。返回挑出的条目数；计时只算执行“还原”。
fn shellUndeleteFromBin(gpa: std.mem.Allocator, hwnd: win32.HWND, dir: []const u16, lo: usize, hi: usize, ms_out: *f64) !usize {
    var pidl: ?*shell.ITEMIDLIST = null;
    try com.check(shell.SHParseDisplayName(L("::{645FF040-5081-101B-9F08-00AA002F954E}"), null, &pidl, 0, null));
    defer win32.CoTaskMemFree(pidl);
    var obj: ?*anyopaque = null;
    try com.check(shell.SHBindToObject(null, pidl.?, null, &IID_IShellFolder2, &obj));
    const sf: *shell.IShellFolder = @ptrCast(obj.?);
    defer sf.release();
    const en = try sf.enumObjects(shell.SHCONTF_FOLDERS | shell.SHCONTF_NONFOLDERS | shell.SHCONTF_INCLUDEHIDDEN);
    defer en.release();
    var picked: std.ArrayList(*shell.ITEMIDLIST) = .empty;
    defer {
        for (picked.items) |it| win32.CoTaskMemFree(it);
        picked.deinit(gpa);
    }
    var batch: [64]?*shell.ITEMIDLIST = undefined;
    while (true) {
        const got = en.next(&batch);
        if (got == 0) break;
        for (batch[0..got]) |item| {
            const it = item.?;
            if (binPick(sf, it, dir, lo, hi)) {
                picked.append(gpa, it) catch win32.CoTaskMemFree(it);
            } else win32.CoTaskMemFree(it);
        }
    }
    if (picked.items.len == 0) return 0;
    // IShellFolder::GetUIObjectOf（槽 10）
    var cm: ?*anyopaque = null;
    try com.check(com.call(fn (*shell.IShellFolder, ?win32.HWND, u32, [*]const *shell.ITEMIDLIST, *const com.GUID, ?*u32, *?*anyopaque) callconv(.winapi) com.HRESULT, sf, 10, .{ hwnd, @as(u32, @intCast(picked.items.len)), picked.items.ptr, &shell.IID_IContextMenu, null, &cm }));
    const menu: *shell.IContextMenu = @ptrCast(cm.?);
    defer menu.release();
    const t0 = qpc();
    try shell.invokeVerb(menu, hwnd, "undelete", 0x400); // CMIC_MASK_FLAG_NO_UI
    ms_out.* = msSince(t0);
    return picked.items.len;
}

/// 回收站里这一项是不是 `dir` 下第 lo..hi 个基准文件（原位置列 = dir，名字 = f{i} 或 f{i}.txt）。
fn binPick(sf: *shell.IShellFolder, it: *const shell.ITEMIDLIST, dir: []const u16, lo: usize, hi: usize) bool {
    var d: SHELLDETAILS = undefined;
    if (com.call(fn (*shell.IShellFolder, *const shell.ITEMIDLIST, u32, *SHELLDETAILS) callconv(.winapi) com.HRESULT, sf, 18, .{ it, 1, &d }) < 0) return false;
    var loc: ?[*:0]u16 = null;
    if (shell.StrRetToStrW(&d.str, it, &loc) < 0) return false;
    defer win32.CoTaskMemFree(loc);
    const l = std.mem.sliceTo(loc.?, 0);
    if (!std.ascii.eqlIgnoreCase(std.mem.sliceAsBytes(l), std.mem.sliceAsBytes(dir))) return false;
    var sr: shell.STRRET = undefined;
    sf.getDisplayNameOf(it, shell.SHGDN_INFOLDER, &sr) catch return false;
    var nm: ?[*:0]u16 = null;
    if (shell.StrRetToStrW(&sr, it, &nm) < 0) return false;
    defer win32.CoTaskMemFree(nm);
    var name: []const u16 = std.mem.sliceTo(nm.?, 0);
    if (name.len > 4 and std.mem.eql(u16, name[name.len - 4 ..], L(".txt"))) name = name[0 .. name.len - 4];
    if (name.len < 2 or name[0] != 'f') return false;
    var v: usize = 0;
    for (name[1..]) |c| {
        if (c < '0' or c > '9') return false;
        v = v * 10 + (c - '0');
    }
    return v >= lo and v < hi;
}

fn binIndexOf(original: []const u16, dir: []const u16) ?usize {
    if (original.len <= dir.len + 1 or !std.ascii.eqlIgnoreCase(std.mem.sliceAsBytes(original[0..dir.len]), std.mem.sliceAsBytes(dir))) return null;
    const name = original[dir.len + 1 ..]; // f123.txt
    if (name.len < 6 or name[0] != 'f') return null;
    var v: usize = 0;
    for (name[1 .. name.len - 4]) |c| {
        if (c < '0' or c > '9') return null;
        v = v * 10 + (c - '0');
    }
    return v;
}

fn benchRecycleBin(gpa: std.mem.Allocator, base: [:0]const u16) !void {
    try out.print("\n### 13. 回收站：读取列表、还原、永久删除\n\n", .{});
    const n = 800;
    var dir: PathBuf = .{};
    _ = dir.set(base);
    dir.push(L("bin"));
    _ = win32.CreateDirectoryW(dir.z(), null);

    // 造文件并删到回收站（这一步就是资源管理器按 Delete 的做法，记下用时作参考）
    var paths: std.ArrayList([:0]const u16) = .empty;
    defer {
        for (paths.items) |p| gpa.free(p);
        paths.deinit(gpa);
    }
    for (0..n) |i| {
        var p: PathBuf = .{};
        _ = p.set(dir.slice());
        p.pushAscii("f{d}.txt", .{i});
        const h = win32.CreateFileW(p.z(), win32.GENERIC_WRITE, 0, null, win32.CREATE_NEW, win32.FILE_ATTRIBUTE_NORMAL, null);
        if (h == win32.INVALID_HANDLE_VALUE) continue;
        var w: u32 = 0;
        _ = win32.WriteFile(h, &file_payload, file_payload.len, &w, null);
        windows.CloseHandle(h);
        try paths.append(gpa, try gpa.dupeSentinel(u16, p.z(), 0));
    }
    const hwnd = win32.CreateWindowExW(0, L("STATIC"), L(""), 0, 0, 0, 10, 10, null, null, null, null) orelse return;
    defer _ = win32.DestroyWindow(hwnd);
    const t_rec = qpc();
    const res = recycle_op.recycle(gpa, hwnd, paths.items, false) catch |e| {
        try out.print("删到回收站失败：{t}\n", .{e});
        return;
    };
    const rec_ms = msSince(t_rec);
    defer recycle_op.freeEntries(gpa, res.entries);
    try out.print("准备：{d} 个 1 KiB 文件用 IFileOperation 删到回收站（资源管理器按 Delete 的做法），用时 {d:.0} ms，拿到 {d} 个回收站条目（对不回原路径的 {d} 个）。\n\n", .{ paths.items.len, rec_ms, res.entries.len, res.unmatched });

    // ---- 读取列表
    try out.print("| 读取回收站列表（含原位置、删除日期） | 耗时 | 条目 |\n|---|---:|---:|\n", .{});
    var ours_best: f64 = std.math.inf(f64);
    var ours_n: usize = 0;
    for (0..3) |_| {
        var items: std.ArrayList(recyclebin.Item) = .empty;
        const t0 = qpc();
        recyclebin.list(gpa, &items) catch {};
        ours_best = @min(ours_best, msSince(t0));
        ours_n = items.items.len;
        recyclebin.freeItems(gpa, &items);
    }
    try out.print("| **zfe：NtQueryDirectoryFile 列 $Recycle.Bin + 读 $I 文件** | {d:.1} ms | {d} |\n", .{ ours_best, ours_n });
    var shell_best: f64 = std.math.inf(f64);
    var shell_n: usize = 0;
    for (0..3) |_| {
        const t0 = qpc();
        shell_n = shellListBin() catch 0;
        shell_best = @min(shell_best, msSince(t0));
    }
    try out.print("| Shell：IShellFolder2 枚举回收站 + GetDetailsOf（资源管理器的做法） | {d:.1} ms | {d} |\n\n", .{ shell_best, shell_n });
    try out.flush();

    // ---- 还原和永久删除：每种做法各处理四分之一，按每项平均比较
    var items: std.ArrayList(recyclebin.Item) = .empty;
    defer recyclebin.freeItems(gpa, &items);
    try recyclebin.list(gpa, &items);
    const q = n / 4;
    var ours_restore: std.ArrayList(recyclebin.Item) = .empty;
    defer ours_restore.deinit(gpa);
    var ours_destroy: std.ArrayList(recyclebin.Item) = .empty;
    defer ours_destroy.deinit(gpa);
    for (items.items) |it| {
        const i = binIndexOf(it.original, dir.slice()) orelse continue;
        if (i < q) try ours_restore.append(gpa, it) else if (i >= 2 * q and i < 3 * q) try ours_destroy.append(gpa, it);
    }
    var shell_restore: std.ArrayList(recycle_op.Entry) = .empty;
    defer shell_restore.deinit(gpa);
    var shell_destroy: std.ArrayList(recycle_op.Entry) = .empty;
    defer shell_destroy.deinit(gpa);
    for (res.entries) |e| {
        const i = binIndexOf(e.original, dir.slice()) orelse continue;
        if (i >= q and i < 2 * q) try shell_restore.append(gpa, e) else if (i >= 3 * q) try shell_destroy.append(gpa, e);
    }

    try out.print("| 操作 | 做法 | 项目数 | 耗时 | 每项 | 成功 |\n|---|---|---:|---:|---:|---:|\n", .{});
    {
        const t0 = qpc();
        const r = recyclebin.restore(ours_restore.items);
        const ms = msSince(t0);
        try out.print("| 还原 | **zfe：$R 改名回原处 + 删 $I** | {d} | {d:.1} ms | {d:.3} ms | {d} |\n", .{ ours_restore.items.len, ms, ms / @as(f64, @floatFromInt(@max(1, ours_restore.items.len))), r.restored });
    }
    {
        var ms: f64 = 0;
        const t0 = qpc();
        const picked = shellUndeleteFromBin(gpa, hwnd, dir.slice(), q, 2 * q, &ms) catch |e| blk: {
            try out.print("（Shell 还原失败：{t}）\n", .{e});
            break :blk 0;
        };
        if (ms == 0) ms = msSince(t0);
        var back: usize = 0;
        for (q..2 * q) |i| {
            var p: PathBuf = .{};
            _ = p.set(dir.slice());
            p.pushAscii("f{d}.txt", .{i});
            if (win32.GetFileAttributesW(p.z()) != win32.INVALID_FILE_ATTRIBUTES) back += 1;
        }
        try out.print("| 还原 | Shell：回收站视图多选后右键“还原”（枚举回收站、GetUIObjectOf、undelete；只计执行还原） | {d} | {d:.1} ms | {d:.3} ms | {d} |\n", .{ picked, ms, ms / @as(f64, @floatFromInt(@max(1, picked))), back });
    }
    try out.flush();
    {
        var stats: fastdelete.Stats = .{};
        const t0 = qpc();
        recyclebin.destroy(gpa, ours_destroy.items, &stats) catch {};
        const ms = msSince(t0);
        try out.print("| 永久删除 | **zfe：fastdelete 删 $R 和 $I** | {d} | {d:.1} ms | {d:.3} ms | {d} |\n", .{ ours_destroy.items.len, ms, ms / @as(f64, @floatFromInt(@max(1, ours_destroy.items.len))), ours_destroy.items.len - @min(ours_destroy.items.len, stats.failed.load(.monotonic)) });
    }
    {
        const t0 = qpc();
        const ok = if (recycle_op.destroyAll(hwnd, shell_destroy.items)) shell_destroy.items.len else |_| 0;
        const ms = msSince(t0);
        try out.print("| 永久删除 | Shell：IFileOperation 删回收站条目 | {d} | {d:.1} ms | {d:.3} ms | {d} |\n", .{ shell_destroy.items.len, ms, ms / @as(f64, @floatFromInt(@max(1, shell_destroy.items.len))), ok });
    }

    // 检查：这批文件在回收站里应该一个都不剩，还原的应该都回到了原处
    var after: std.ArrayList(recyclebin.Item) = .empty;
    defer recyclebin.freeItems(gpa, &after);
    recyclebin.list(gpa, &after) catch {};
    var left: usize = 0;
    for (after.items) |it| {
        if (binIndexOf(it.original, dir.slice()) != null) left += 1;
    }
    var back: usize = 0;
    for (paths.items) |p| {
        if (win32.GetFileAttributesW(p) != win32.INVALID_FILE_ATTRIBUTES) back += 1;
    }
    try out.print("\n检查：回收站里还剩这批文件 {d} 个（应为 0），回到原处的 {d} 个（应为 {d}）。" ++
        "Shell 的“还原”和“删除”每项都要走一遍右键菜单 / 文件操作引擎；zfe 直接做文件系统上同样的两步。\n", .{ left, back, ours_restore.items.len + shell_restore.items.len });
    try out.flush();

    try benchMoveToBin(gpa, hwnd, dir.slice());
}

/// 删到回收站：zfe 自己写 `$I`、把文件改名成 `$R`，对比 IFileOperation。各删一半同样的文件。
fn benchMoveToBin(gpa: std.mem.Allocator, hwnd: win32.HWND, dir: []const u16) !void {
    const n = 600;
    try out.print("\n| 删到回收站（{d} 个 1 KiB 文件，各删一半） | 耗时 | 每项 | 进了回收站 |\n|---|---:|---:|---:|\n", .{n});
    var paths: std.ArrayList([:0]const u16) = .empty;
    defer {
        for (paths.items) |p| gpa.free(p);
        paths.deinit(gpa);
    }
    for (0..n) |i| {
        var p: PathBuf = .{};
        _ = p.set(dir);
        p.pushAscii("g{d}.txt", .{i});
        const h = win32.CreateFileW(p.z(), win32.GENERIC_WRITE, 0, null, win32.CREATE_NEW, win32.FILE_ATTRIBUTE_NORMAL, null);
        if (h == win32.INVALID_HANDLE_VALUE) continue;
        var w: u32 = 0;
        _ = win32.WriteFile(h, &file_payload, file_payload.len, &w, null);
        windows.CloseHandle(h);
        try paths.append(gpa, try gpa.dupeSentinel(u16, p.z(), 0));
    }
    const half = paths.items.len / 2;
    const shell_before = shellListBin() catch 0;

    var ours: std.ArrayList(recyclebin.Item) = .empty;
    defer recyclebin.freeItems(gpa, &ours);
    var fallback: std.ArrayList(usize) = .empty;
    defer fallback.deinit(gpa);
    const t0 = qpc();
    const mr = try recyclebin.moveToBin(gpa, paths.items[0..half], &ours, &fallback);
    const ours_ms = msSince(t0);
    try out.print("| **zfe：写 $I + NtSetInformationFile 改名成 $R** | {d:.1} ms | {d:.3} ms | {d} |\n", .{ ours_ms, ours_ms / @as(f64, @floatFromInt(@max(1, half))), mr.moved });

    const t1 = qpc();
    const sr = recycle_op.recycle(gpa, hwnd, paths.items[half..], false) catch |e| {
        try out.print("| Shell：IFileOperation（FOFX_RECYCLEONDELETE） | 失败：{t} | | |\n", .{e});
        return;
    };
    defer recycle_op.freeEntries(gpa, sr.entries);
    const shell_ms = msSince(t1);
    try out.print("| Shell：IFileOperation（FOFX_RECYCLEONDELETE，资源管理器的做法） | {d:.1} ms | {d:.3} ms | {d} |\n\n", .{ shell_ms, shell_ms / @as(f64, @floatFromInt(@max(1, paths.items.len - half))), sr.entries.len });

    if (mr.reason.len > 0) try out.print("有 {d} 个没法自己删、交给了 Shell，原因：{s}。\n", .{ fallback.items.len, mr.reason });
    // 检查：自己删的在 Shell 的回收站视图里也看得到、原处没有了，并且能用自己的还原搬回来
    const shell_after = shellListBin() catch 0;
    var gone: usize = 0;
    for (paths.items[0..half]) |p| {
        if (win32.GetFileAttributesW(p) == win32.INVALID_FILE_ATTRIBUTES) gone += 1;
    }
    try out.print("检查：zfe 删的 {d} 个原处已不存在 {d} 个；Shell 的回收站视图里条目从 {d} 个变成 {d} 个（两种做法加起来应多 {d} 个）。\n", .{ half, gone, shell_before, shell_after, mr.moved + sr.entries.len });
    const r = recyclebin.restore(ours.items);
    var back: usize = 0;
    for (paths.items[0..half]) |p| {
        if (win32.GetFileAttributesW(p) != win32.INVALID_FILE_ATTRIBUTES) back += 1;
    }
    try out.print("自己删的再用自己的还原：还原 {d} 个，回到原处 {d} 个。\n", .{ r.restored, back });
    // 清理：Shell 删的那一半永久删掉
    var all: std.ArrayList(recyclebin.Item) = .empty;
    defer recyclebin.freeItems(gpa, &all);
    recyclebin.list(gpa, &all) catch {};
    var mine: std.ArrayList(recyclebin.Item) = .empty;
    defer mine.deinit(gpa);
    for (all.items) |it| {
        if (std.mem.startsWith(u16, it.original, dir) and it.original.len > dir.len + 2 and it.original[dir.len + 1] == 'g') try mine.append(gpa, it);
    }
    var stats: fastdelete.Stats = .{};
    recyclebin.destroy(gpa, mine.items, &stats) catch {};
    try out.flush();
}

// ============================================================================ 14. 压缩包

extern "kernel32" fn GetEnvironmentVariableW([*:0]const u16, [*]u16, u32) callconv(.winapi) u32;
const BHID_EnumItems = com.GUID.parse("{94f60519-2850-4924-aa5a-d15e84868039}");
const IID_IEnumShellItems = com.GUID.parse("{70629033-e363-4a28-a567-0db78006e6d7}");

const TreeCount = struct { files: u64 = 0, bytes: u64 = 0 };

/// 递归数文件个数和字节数（NT 枚举，不跟随链接）。
fn countTree(gpa: std.mem.Allocator, path: []const u16, acc: *TreeCount) void {
    var nb: [4200]u16 = undefined;
    const ntp = core.path.toNt(&nb, path) catch return;
    var list: core.entries.List = .{};
    defer list.deinit(gpa);
    const raw = gpa.alignedAlloc(u8, .@"8", dirscan.buffer_size) catch return;
    defer gpa.free(raw);
    const never: std.atomic.Value(u32) = .init(0);
    dirscan.scan(gpa, ntp, &list, raw[0..dirscan.buffer_size], .{ .current = &never, .mine = 0 }) catch return;
    const s = list.items.slice();
    for (0..list.len()) |i| {
        const a = s.items(.attrs)[i];
        const n = list.name(@intCast(i));
        if (a.DIRECTORY) {
            if (a.REPARSE_POINT or std.mem.eql(u16, n, L(".")) or std.mem.eql(u16, n, L(".."))) continue;
            var pb: PathBuf = .{};
            _ = pb.set(path);
            pb.push(n);
            countTree(gpa, pb.slice(), acc);
        } else {
            acc.files += 1;
            acc.bytes += s.items(.size)[i];
        }
    }
}

/// Shell 的 zip 文件夹（zipfldr）：IShellFolder 枚举根下的条目并取显示名——资源管理器打开 zip 的做法。
fn shellListZip(zip_path: [:0]const u16) !usize {
    const sf = try shell.IShellFolder.fromPath(zip_path.ptr);
    defer sf.release();
    const en = try sf.enumObjects(shell.SHCONTF_FOLDERS | shell.SHCONTF_NONFOLDERS | shell.SHCONTF_INCLUDEHIDDEN);
    defer en.release();
    var n: usize = 0;
    var batch: [64]?*shell.ITEMIDLIST = undefined;
    while (true) {
        const got = en.next(&batch);
        if (got == 0) break;
        for (batch[0..got]) |item| {
            const it = item.?;
            defer win32.CoTaskMemFree(it);
            var sr: shell.STRRET = undefined;
            sf.getDisplayNameOf(it, shell.SHGDN_INFOLDER, &sr) catch continue;
            var str: ?[*:0]u16 = null;
            if (shell.StrRetToStrW(&sr, it, &str) >= 0) win32.CoTaskMemFree(str);
            n += 1;
        }
    }
    return n;
}

/// Shell 解压：把 zip 文件夹里的全部条目用 IFileOperation::CopyItems 复制出来（资源管理器拖出 / “全部解压”走的也是 zipfldr）。
fn shellExtractZip(zip_path: [:0]const u16, dest: [:0]const u16) !void {
    const zi = try shell.IShellItem.fromPath(zip_path.ptr);
    defer zi.release();
    var en: ?*anyopaque = null;
    try com.check(com.call(fn (*shell.IShellItem, ?*anyopaque, *const com.GUID, *const com.GUID, *?*anyopaque) callconv(.winapi) com.HRESULT, zi, 3, .{ null, &BHID_EnumItems, &IID_IEnumShellItems, &en }));
    defer com.release(en.?);
    const di = try shell.IShellItem.fromPath(dest.ptr);
    defer di.release();
    const op = try shell.IFileOperation.create();
    defer op.release();
    try op.setOperationFlags(shell.FOF_NO_UI);
    // IFileOperation::CopyItems（槽 17）：接受 IEnumShellItems
    try com.check(com.call(fn (*shell.IFileOperation, *anyopaque, *shell.IShellItem) callconv(.winapi) com.HRESULT, op, 17, .{ en.?, di }));
    try op.performOperations();
}

fn benchZip(gpa: std.mem.Allocator, base: [:0]const u16) !void {
    try out.print("\n### 14. 压缩包：打开 zip、全部解压\n\n", .{});
    var envbuf: [1024]u16 = undefined;
    const n = GetEnvironmentVariableW(L("ZFE_BENCH_ZIP"), &envbuf, envbuf.len);
    if (n == 0 or n >= envbuf.len) {
        try out.print("（跳过：没有设置 ZFE_BENCH_ZIP）\n", .{});
        return;
    }
    envbuf[n] = 0;
    const zp = envbuf[0..n :0];

    // ---- 打开并列出根文件夹
    var ours_best: f64 = std.math.inf(f64);
    var ours_n: usize = 0;
    var total_entries: usize = 0;
    for (0..3) |_| {
        const t0 = qpc();
        const a = try ziparchive.Archive.open(gpa, zp);
        var list: core.entries.List = .{};
        try a.listDir(gpa, &.{}, &list);
        ours_best = @min(ours_best, msSince(t0));
        ours_n = list.len();
        total_entries = a.entries.len;
        list.deinit(gpa);
        a.close();
    }
    var shell_best: f64 = std.math.inf(f64);
    var shell_n: usize = 0;
    for (0..3) |_| {
        const t0 = qpc();
        shell_n = shellListZip(zp) catch 0;
        shell_best = @min(shell_best, msSince(t0));
    }
    try out.print("压缩包里共 {d} 个条目。\n\n| 打开 zip、列出根文件夹 | 耗时 | 根下条目 |\n|---|---:|---:|\n", .{total_entries});
    try out.print("| **zfe：映射文件 + 解析中央目录** | {d:.2} ms | {d} |\n", .{ ours_best, ours_n });
    try out.print("| Shell：zip 文件夹（IShellFolder 枚举 + 显示名，资源管理器的做法） | {d:.2} ms | {d} |\n\n", .{ shell_best, shell_n });
    try out.flush();

    // ---- 全部解压
    try out.print("| 全部解压 | 耗时 | 文件 | 字节 |\n|---|---:|---:|---:|\n", .{});
    const cpus = @min(16, std.Thread.getCpuCount() catch 4);
    const Variant = struct { name: []const u8, threads: usize, dir: []const u16 };
    const variants = [_]Variant{
        .{ .name = "**zfe：多线程解压**", .threads = cpus, .dir = L("zip-ours") },
        .{ .name = "zfe：单线程", .threads = 1, .dir = L("zip-ours1") },
    };
    var counts: [3]TreeCount = .{ .{}, .{}, .{} };
    for (variants, 0..) |v, vi| {
        var d: PathBuf = .{};
        _ = d.set(base);
        d.push(v.dir);
        const a = try ziparchive.Archive.open(gpa, zp);
        defer a.close();
        var stats: ziparchive.Stats = .{};
        const t0 = qpc();
        try ziparchive.extract(gpa, a, &.{}, &.{}, d.slice(), v.threads, &stats);
        const ms = msSince(t0);
        countTree(gpa, d.slice(), &counts[vi]);
        try out.print("| {s}（{d} 线程） | {d:.0} ms | {d} | {d} |\n", .{ v.name, v.threads, ms, counts[vi].files, counts[vi].bytes });
        try out.flush();
    }
    {
        var d: PathBuf = .{};
        _ = d.set(base);
        d.push(L("zip-shell"));
        _ = win32.CreateDirectoryW(d.z(), null);
        const t0 = qpc();
        const ok = if (shellExtractZip(zp, d.z())) true else |_| false;
        const ms = msSince(t0);
        countTree(gpa, d.slice(), &counts[2]);
        try out.print("| Shell：IFileOperation 从 zip 文件夹复制出来 | {d:.0} ms{s} | {d} | {d} |\n", .{ ms, if (ok) "" else "（报错）", counts[2].files, counts[2].bytes });
    }
    try out.print("\n检查：三种做法解出的文件数和字节数{s}。\n", .{if (counts[0].files == counts[2].files and counts[0].bytes == counts[2].bytes and counts[1].files == counts[0].files) "一致" else "不一致"});
    try out.flush();
}

// ============================================================================ 15. 新建 zip

fn writeFileBytes(path: [:0]const u16, bytes: []const u8) void {
    const h = win32.CreateFileW(path, win32.GENERIC_WRITE, 0, null, win32.CREATE_NEW, win32.FILE_ATTRIBUTE_NORMAL, null);
    if (h == win32.INVALID_HANDLE_VALUE) return;
    defer windows.CloseHandle(h);
    var rest = bytes;
    while (rest.len > 0) {
        var w: u32 = 0;
        if (!win32.WriteFile(h, rest.ptr, @intCast(@min(rest.len, 1 << 30)), &w, null).toBool() or w == 0) return;
        rest = rest[w..];
    }
}

/// Shell 的“发送到 → 压缩(zipped)文件夹”/ 把文件拖到 zip 上：先放一个空 zip（只有结束记录），
/// 取源文件夹里各项的 IDataObject 和这个 zip 的 IDropTarget（都用 IShellFolder::GetUIObjectOf），
/// 模拟一次放置（DragEnter + Drop，左键、复制；做法同 Raymond Chen《Simulating a drop》），zipfldr 负责压缩。
fn shellCreateZip(gpa: std.mem.Allocator, tops: []const []const u16, zip_path: [:0]const u16) !void {
    var empty: [22]u8 = @splat(0);
    empty[0] = 'P';
    empty[1] = 'K';
    empty[2] = 5;
    empty[3] = 6;
    writeFileBytes(zip_path, &empty);
    var srcs: shell.ItemSet = .{};
    defer srcs.deinit(gpa);
    for (tops) |t| {
        var pb: PathBuf = .{};
        _ = pb.set(t);
        try srcs.add(gpa, pb.z());
    }
    var dst: shell.ItemSet = .{};
    defer dst.deinit(gpa);
    try dst.add(gpa, zip_path);
    const hwnd = win32.GetDesktopWindow() orelse return error.NoWindow;
    const data = try srcs.uiObject(gpa, hwnd, &IID_IDataObject);
    defer com.release(data);
    const target = try dst.uiObject(gpa, hwnd, &IID_IDropTarget);
    defer com.release(target);
    const MK_LBUTTON = 1;
    const DROPEFFECT_COPY = 1;
    const POINTL = extern struct { x: i32, y: i32 };
    const pt: POINTL = .{ .x = 0, .y = 0 };
    var effect: u32 = DROPEFFECT_COPY;
    try com.check(com.call(fn (*anyopaque, *anyopaque, u32, POINTL, *u32) callconv(.winapi) com.HRESULT, target, 3, .{ data, MK_LBUTTON, pt, &effect }));
    if (effect & DROPEFFECT_COPY == 0) {
        _ = com.call(fn (*anyopaque) callconv(.winapi) com.HRESULT, target, 5, .{});
        return error.DropRefused;
    }
    effect = DROPEFFECT_COPY;
    try com.check(com.call(fn (*anyopaque, *anyopaque, u32, POINTL, *u32) callconv(.winapi) com.HRESULT, target, 6, .{ data, MK_LBUTTON, pt, &effect }));
}

const IID_IDropTarget = com.GUID.parse("{00000122-0000-0000-c000-000000000046}");
const IID_IDataObject = com.GUID.parse("{0000010e-0000-0000-c000-000000000046}");

/// zipfldr 的放置目标是在自己的后台线程里写 zip 的（PerformOperations 返回时 zip 可能还是空的）：
/// 一边处理本线程的消息，一边等到 zip 里的文件条目数够了。返回是否等到。
fn waitZipComplete(gpa: std.mem.Allocator, zip_path: [:0]const u16, want_files: u64, timeout_ms: u32) bool {
    const t0 = qpc();
    while (msSince(t0) < @as(f64, @floatFromInt(timeout_ms))) {
        var msg: win32.MSG = undefined;
        while (win32.PeekMessageW(&msg, null, 0, 0, 1).toBool()) { // PM_REMOVE
            _ = win32.TranslateMessage(&msg);
            _ = win32.DispatchMessageW(&msg);
        }
        if (ziparchive.Archive.open(gpa, zip_path)) |a| {
            defer a.close();
            var n: u64 = 0;
            for (a.entries) |e| {
                if (!e.dir) n += 1;
            }
            if (n >= want_files) return true;
        } else |_| {}
        win32.Sleep(50);
    }
    return false;
}

fn fileLen(path: [:0]const u16) u64 {
    const h = win32.CreateFileW(path, win32.GENERIC_READ, win32.FILE_SHARE_ALL, null, win32.OPEN_EXISTING, 0, null);
    if (h == win32.INVALID_HANDLE_VALUE) return 0;
    defer windows.CloseHandle(h);
    var sz: i64 = 0;
    if (!GetFileSizeEx(h, &sz).toBool()) return 0;
    return @intCast(sz);
}
extern "kernel32" fn GetFileSizeEx(windows.HANDLE, *i64) callconv(.winapi) win32.BOOL;

fn benchZipCreate(gpa: std.mem.Allocator, base: [:0]const u16) !void {
    try out.print("\n### 15. 新建 zip（“压缩为 ZIP 文件”）\n\n", .{});
    // 源：1200 个文本类文件（1 ~ 48 KiB，像日志 / 源代码，好压缩）分在 12 个子文件夹，
    // 40 个 256 KiB 的伪随机文件（压不动，应该 store），再加一个 40 MiB 的文本（走大文件流式路径）
    var src: PathBuf = .{};
    _ = src.set(base);
    src.push(L("zipsrc"));
    _ = win32.CreateDirectoryW(src.z(), null);
    var prng = std.Random.DefaultPrng.init(42);
    const rnd = prng.random();
    const words = [_][]const u8{ "error ", "warning ", "info ", "request ", "handler ", "user=", "id=", "time=", "ok ", "200 ", "404 ", "GET ", "/api/v1/items ", "\n" };
    const text = try gpa.alloc(u8, 48 * 1024);
    defer gpa.free(text);
    var tn: usize = 0;
    while (tn < text.len) {
        const wd = words[rnd.uintLessThan(usize, words.len)];
        const k = @min(wd.len, text.len - tn);
        @memcpy(text[tn..][0..k], wd[0..k]);
        tn += k;
    }
    var files: u64 = 0;
    var bytes: u64 = 0;
    for (0..12) |d| {
        var dp: PathBuf = .{};
        _ = dp.set(src.slice());
        dp.pushAscii("dir{d}", .{d});
        _ = win32.CreateDirectoryW(dp.z(), null);
        for (0..100) |f| {
            var fp: PathBuf = .{};
            _ = fp.set(dp.slice());
            fp.pushAscii("log{d}.txt", .{f});
            const len = 1024 + rnd.uintLessThan(usize, 47 * 1024);
            writeFileBytes(fp.z(), text[0..len]);
            files += 1;
            bytes += len;
        }
    }
    const noise = try gpa.alloc(u8, 256 * 1024);
    defer gpa.free(noise);
    for (0..40) |f| {
        rnd.bytes(noise);
        var fp: PathBuf = .{};
        _ = fp.set(src.slice());
        fp.pushAscii("blob{d}.bin", .{f});
        writeFileBytes(fp.z(), noise);
        files += 1;
        bytes += noise.len;
    }
    {
        const bigf = try gpa.alloc(u8, 40 * 1024 * 1024);
        defer gpa.free(bigf);
        var o: usize = 0;
        while (o < bigf.len) : (o += text.len) {
            const k = @min(text.len, bigf.len - o);
            @memcpy(bigf[o..][0..k], text[0..k]);
        }
        var fp: PathBuf = .{};
        _ = fp.set(src.slice());
        fp.push(L("big.log"));
        writeFileBytes(fp.z(), bigf);
        files += 1;
        bytes += bigf.len;
    }
    try out.print("源文件夹：{d} 个文件，共 {d:.1} MiB（文本类、压不动的随机数据、一个 40 MiB 的大文件）。\n\n", .{ files, @as(f64, @floatFromInt(bytes)) / (1024 * 1024) });
    try out.print("| 做法 | 耗时 | zip 大小 | 解开后文件 | 解开后字节 |\n|---|---:|---:|---:|---:|\n", .{});
    try out.flush();

    // 把源文件夹里的每一项作为一个来源（和在文件夹里全选后“压缩为 ZIP 文件”一样）
    var tops: std.ArrayList([]const u16) = .empty;
    defer {
        for (tops.items) |t| gpa.free(t);
        tops.deinit(gpa);
    }
    for (0..12) |d| {
        var dp: PathBuf = .{};
        _ = dp.set(src.slice());
        dp.pushAscii("dir{d}", .{d});
        try tops.append(gpa, try gpa.dupe(u16, dp.slice()));
    }
    for (0..40) |f| {
        var fp: PathBuf = .{};
        _ = fp.set(src.slice());
        fp.pushAscii("blob{d}.bin", .{f});
        try tops.append(gpa, try gpa.dupe(u16, fp.slice()));
    }
    {
        var fp: PathBuf = .{};
        _ = fp.set(src.slice());
        fp.push(L("big.log"));
        try tops.append(gpa, try gpa.dupe(u16, fp.slice()));
    }

    const cpus = @min(16, std.Thread.getCpuCount() catch 4);
    const Variant = struct { name: []const u8, threads: usize, file: []const u16, check: []const u16 };
    const variants = [_]Variant{
        .{ .name = "**zfe：多线程 deflate，各线程直接写到预留的位置**", .threads = cpus, .file = L("new-ours.zip"), .check = L("new-ours-x") },
        .{ .name = "zfe：单线程", .threads = 1, .file = L("new-ours1.zip"), .check = L("new-ours1-x") },
    };
    for (variants) |v| {
        var zp: PathBuf = .{};
        _ = zp.set(base);
        zp.push(v.file);
        var st: zipcreate.Stats = .{};
        const t0 = qpc();
        const res = zipcreate.create(gpa, tops.items, zp.z(), .{ .threads = v.threads }, &st);
        const ms = msSince(t0);
        var tc: TreeCount = .{};
        if (res) |_| {
            // 用自己的解压解开核对
            var xp: PathBuf = .{};
            _ = xp.set(base);
            xp.push(v.check);
            const a = try ziparchive.Archive.open(gpa, zp.z());
            defer a.close();
            var xs: ziparchive.Stats = .{};
            try ziparchive.extract(gpa, a, &.{}, &.{}, xp.slice(), cpus, &xs);
            countTree(gpa, xp.slice(), &tc);
        } else |e| try out.print("（{s} 失败：{t}）\n", .{ v.name, e });
        try out.print("| {s}（{d} 线程） | {d:.0} ms | {d:.1} MiB | {d} | {d} |\n", .{ v.name, v.threads, ms, @as(f64, @floatFromInt(fileLen(zp.z()))) / (1024 * 1024), tc.files, tc.bytes });
        try out.flush();
    }
    {
        var zp: PathBuf = .{};
        _ = zp.set(base);
        zp.push(L("new-shell.zip"));
        const t0 = qpc();
        var err: ?anyerror = null;
        shellCreateZip(gpa, tops.items, zp.z()) catch |e| {
            err = e;
        };
        const ok = err == null;
        var ebuf: [64]u8 = undefined;
        const etext: []const u8 = if (err) |e| (std.fmt.bufPrint(&ebuf, "：{s} 0x{X:0>8}", .{ @errorName(e), @as(u32, @bitCast(com.last_hr)) }) catch "") else "";
        const done = ok and waitZipComplete(gpa, zp.z(), files, 180_000);
        const ms = msSince(t0);
        var tc: TreeCount = .{};
        var xp: PathBuf = .{};
        _ = xp.set(base);
        xp.push(L("new-shell-x"));
        if (ziparchive.Archive.open(gpa, zp.z())) |a| {
            defer a.close();
            var xs: ziparchive.Stats = .{};
            ziparchive.extract(gpa, a, &.{}, &.{}, xp.slice(), cpus, &xs) catch {};
            countTree(gpa, xp.slice(), &tc);
        } else |_| {}
        try out.print("| Shell：空 zip + 把各项放到它上面（zip 的 IDropTarget，“发送到 → 压缩文件夹”的做法；zipfldr 在后台线程写，计到 zip 写完） | {d:.0} ms{s}{s} | {d:.1} MiB | {d} | {d} |\n", .{ ms, etext, if (!ok) "（报错）" else if (!done) "（3 分钟内没写完）" else "", @as(f64, @floatFromInt(fileLen(zp.z()))) / (1024 * 1024), tc.files, tc.bytes });
    }
    // 资源管理器能不能打开我们的 zip：用 zipfldr 列根目录
    var ours: PathBuf = .{};
    _ = ours.set(base);
    ours.push(L("new-ours.zip"));
    const listed = shellListZip(ours.z()) catch 0;
    try out.print("\n检查：源 {d} 个文件 {d} 字节；资源管理器的 zip 文件夹打开 zfe 生成的 zip，根下列出 {d} 项（应为 {d}）。\n", .{ files, bytes, listed, tops.items.len });
    try out.flush();
}

// ============================================================================ 16. “类型”列

fn benchTypeNames(gpa: std.mem.Allocator) !void {
    try out.print("\n### 16. “类型”列：10 万个文件名取类型名\n\n", .{});
    // 60 种扩展名（常见的和没人认识的混在一起），10 万个文件轮流用
    const exts = [_][]const u8{ "txt", "log", "jpg", "png", "pdf", "docx", "xlsx", "zip", "exe", "dll", "lnk", "mp4", "mp3", "json", "xml", "html", "css", "js", "zig", "c", "h", "cpp", "rs", "py", "md", "ini", "cfg", "bat", "ps1", "msi", "iso", "7z", "rar", "gz", "tar", "svg", "gif", "bmp", "webp", "ico", "ttf", "otf", "wav", "flac", "mkv", "avi", "mov", "csv", "tsv", "sql", "db", "bak", "tmp", "dat", "bin", "q1x", "zz9", "foo", "bar", "" };
    const n = 100_000;
    var names: std.ArrayList([:0]u16) = .empty;
    defer {
        for (names.items) |x| gpa.free(x);
        names.deinit(gpa);
    }
    var buf: [64]u8 = undefined;
    for (0..n) |i| {
        const e = exts[i % exts.len];
        const s = if (e.len > 0) try std.fmt.bufPrint(&buf, "file{d}.{s}", .{ i, e }) else try std.fmt.bufPrint(&buf, "file{d}", .{i});
        try names.append(gpa, try std.unicode.utf8ToUtf16LeAllocZ(gpa, s));
    }
    try out.print("| 做法 | 耗时 | 每项 |\n|---|---:|---:|\n", .{});
    {
        // 每个文件都问一次（不缓存；资源管理器按项取类型名的成本下限）
        var sum: usize = 0;
        const t0 = qpc();
        for (names.items) |nm| {
            var sfi: win32.SHFILEINFOW = .{};
            _ = win32.SHGetFileInfoW(nm.ptr, 0x80, &sfi, @sizeOf(win32.SHFILEINFOW), 0x400 | win32.SHGFI_USEFILEATTRIBUTES);
            sum += std.mem.sliceTo(&sfi.szTypeName, 0).len;
        }
        const ms = msSince(t0);
        try out.print("| Shell：每个文件调一次 SHGetFileInfoW(SHGFI_TYPENAME) | {d:.1} ms | {d:.2} µs |\n", .{ ms, ms * 1000 / n });
        std.mem.doNotOptimizeAway(sum);
    }
    {
        var c: typename.Cache = .{};
        defer c.deinit();
        var sum: usize = 0;
        const t0 = qpc();
        for (names.items) |nm| sum += c.get(nm, false).len;
        const ms = msSince(t0);
        try out.print("| **zfe：每种扩展名问一次，之后查哈希表** | {d:.1} ms | {d:.2} µs |\n", .{ ms, ms * 1000 / n });
        std.mem.doNotOptimizeAway(sum);
    }
    // 每个文件的“扩展名”都不一样（日志轮转、按日期备份，Arke 基准用的 10 万项文件夹也是这样：`notes-5.md.100000-5`）
    var uniq: std.ArrayList([:0]u16) = .empty;
    defer {
        for (uniq.items) |x| gpa.free(x);
        uniq.deinit(gpa);
    }
    for (0..20_000) |i| {
        const s = try std.fmt.bufPrint(&buf, "notes-{d}.md.20000-{d}", .{ i, i });
        try uniq.append(gpa, try std.unicode.utf8ToUtf16LeAllocZ(gpa, s));
    }
    {
        const t0 = qpc();
        for (uniq.items) |nm| {
            var sfi: win32.SHFILEINFOW = .{};
            _ = win32.SHGetFileInfoW(nm.ptr, 0x80, &sfi, @sizeOf(win32.SHFILEINFOW), 0x400 | win32.SHGFI_USEFILEATTRIBUTES);
            std.mem.doNotOptimizeAway(sfi.szTypeName[0]);
        }
        const ms = msSince(t0);
        try out.print("| 2 万个各不相同的扩展名：每个调一次 SHGetFileInfoW | {d:.1} ms | {d:.2} µs |\n", .{ ms, ms * 1000 / @as(f64, @floatFromInt(uniq.items.len)) });
    }
    {
        var c: typename.Cache = .{};
        defer c.deinit();
        var sum: usize = 0;
        const t0 = qpc();
        for (uniq.items) |nm| sum += c.get(nm, false).len;
        const ms = msSince(t0);
        try out.print("| **2 万个各不相同的扩展名：zfe（没登记的照系统写法自己拼）** | {d:.1} ms | {d:.2} µs |\n", .{ ms, ms * 1000 / @as(f64, @floatFromInt(uniq.items.len)) });
        std.mem.doNotOptimizeAway(sum);
    }
    // 逐项核对：和每个文件都问系统得到的一模一样
    {
        var c: typename.Cache = .{};
        defer c.deinit();
        var bad: usize = 0;
        for ([_][]const [:0]u16{ names.items, uniq.items }) |set| for (set) |nm| {
            var sfi: win32.SHFILEINFOW = .{};
            _ = win32.SHGetFileInfoW(nm.ptr, 0x80, &sfi, @sizeOf(win32.SHFILEINFOW), 0x400 | win32.SHGFI_USEFILEATTRIBUTES);
            const want = std.mem.sliceTo(&sfi.szTypeName, 0);
            const got = c.get(nm, false);
            if (want.len > 0 and !std.mem.eql(u16, want, got)) {
                if (bad < 5) try out.print("\n不一致：{f} → 系统 “{f}”，zfe “{f}”\n", .{ std.unicode.fmtUtf16Le(nm), std.unicode.fmtUtf16Le(want), std.unicode.fmtUtf16Le(got) });
                bad += 1;
            }
        };
        try out.print("\n逐项核对 {d} 个文件名：和系统给的类型名{s}\n", .{ names.items.len + uniq.items.len, if (bad == 0) "完全一致" else "有不一致" });
        try out.flush();
        if (bad > 0) return error.TypeNameMismatch;
    }
    try out.flush();
}

// ---------------------------------------------------------------- 17. 文件夹大小

const SizeSum = struct { bytes: u64 = 0, files: u64 = 0 };

fn findSizeRec(pb: *PathBuf, sum: *SizeSum) void {
    const base = pb.len;
    pb.push(L("*"));
    var fd: win32.WIN32_FIND_DATAW = undefined;
    const h = win32.FindFirstFileExW(pb.z(), win32.FindExInfoBasic, &fd, win32.FindExSearchNameMatch, null, win32.FIND_FIRST_EX_LARGE_FETCH);
    pb.len = base;
    pb.buf[base] = 0;
    if (h == win32.INVALID_HANDLE_VALUE) return;
    defer _ = win32.FindClose(h);
    while (true) {
        const name = std.mem.sliceTo(&fd.cFileName, 0);
        if (!(name.len == 1 and name[0] == '.') and !(name.len == 2 and name[0] == '.' and name[1] == '.')) {
            const attrs: windows.FILE.ATTRIBUTE = @bitCast(fd.dwFileAttributes);
            if (!attrs.DIRECTORY) {
                sum.bytes += @as(u64, fd.nFileSizeHigh) << 32 | fd.nFileSizeLow;
                sum.files += 1;
            } else if (!attrs.REPARSE_POINT and pb.len + name.len + 2 < pb.buf.len) {
                pb.push(name);
                findSizeRec(pb, sum);
                pb.len = base;
                pb.buf[base] = 0;
            }
        }
        if (!win32.FindNextFileW(h, &fd).toBool()) break;
    }
}

fn benchFolderSizes(gpa: std.mem.Allocator) !void {
    var win_buf: [300]u16 = undefined;
    const sl = win32.GetSystemDirectoryW(&win_buf, win_buf.len);
    if (sl < 4) return;
    const cut = std.mem.lastIndexOfScalar(u16, win_buf[0..sl], '\\') orelse return;
    win_buf[cut] = 0;
    const root: [:0]const u16 = win_buf[0..cut :0];

    // C:\Windows 下的每个子文件夹（不含目录联接），和在资源管理器里打开 C:\Windows 看到的一样
    var names: std.ArrayList([]u16) = .empty;
    defer {
        for (names.items) |n| gpa.free(n);
        names.deinit(gpa);
    }
    {
        var pb: PathBuf = .{};
        _ = pb.set(root);
        pb.push(L("*"));
        var fd: win32.WIN32_FIND_DATAW = undefined;
        const h = win32.FindFirstFileExW(pb.z(), win32.FindExInfoBasic, &fd, win32.FindExSearchNameMatch, null, 0);
        if (h == win32.INVALID_HANDLE_VALUE) return;
        defer _ = win32.FindClose(h);
        while (true) {
            const name = std.mem.sliceTo(&fd.cFileName, 0);
            const attrs: windows.FILE.ATTRIBUTE = @bitCast(fd.dwFileAttributes);
            if (attrs.DIRECTORY and !attrs.REPARSE_POINT and !(name.len == 1 and name[0] == '.') and !(name.len == 2 and name[0] == '.' and name[1] == '.')) {
                try names.append(gpa, try gpa.dupe(u16, name));
            }
            if (!win32.FindNextFileW(h, &fd).toBool()) break;
        }
    }
    var nt_buf: [core.path.max_len + 8]u16 = undefined;
    const root_nt = try core.path.toNt(&nt_buf, root);

    try out.print("\n### 17. 文件夹大小：C:\\Windows 下 {d} 个子文件夹各自的总大小（“大小”列）\n\n", .{names.items.len});
    try out.print("| 做法 | 耗时 | 文件 | 字节 | 相对 zfe |\n|---|---:|---:|---:|---:|\n", .{});
    try out.flush();

    const totals = try gpa.alloc(foldersize.Total, names.items.len);
    defer gpa.free(totals);
    var gen: std.atomic.Value(u32) = .init(1);
    var zfe_ms: f64 = 0;
    const Variant = struct { label: []const u8, threads: u32 };
    const variants = [_]Variant{
        .{ .label = "**zfe：NT 枚举，所有子文件夹的目录放进同一个任务栈，多线程**", .threads = 0 },
        .{ .label = "zfe：同上，单线程", .threads = 1 },
    };
    for (variants, 0..) |v, vi| {
        var best: f64 = std.math.inf(f64);
        var sum: SizeSum = .{};
        for (0..2) |_| {
            @memset(totals, .{});
            const t0 = qpc();
            try foldersize.run(gpa, root_nt, @ptrCast(names.items), totals, .{ .current = &gen, .mine = 1 }, null, v.threads);
            best = @min(best, msSince(t0));
            sum = .{};
            for (totals) |*t| {
                sum.bytes += t.bytes.load(.monotonic);
                sum.files += t.files.load(.monotonic);
            }
        }
        if (vi == 0) zfe_ms = best;
        try out.print("| {s} | {d:.0} ms | {d} | {d} | {d:.2}× |\n", .{ v.label, best, sum.files, sum.bytes, best / zfe_ms });
        try out.flush();
    }
    {
        var best: f64 = std.math.inf(f64);
        var sum: SizeSum = .{};
        for (0..2) |_| {
            sum = .{};
            const t0 = qpc();
            for (names.items) |n| {
                var pb: PathBuf = .{};
                _ = pb.set(root);
                pb.push(n);
                findSizeRec(&pb, &sum);
            }
            best = @min(best, msSince(t0));
        }
        try out.print("| FindFirstFileExW（Basic + LARGE_FETCH）逐个子文件夹递归，单线程 | {d:.0} ms | {d} | {d} | {d:.2}× |\n", .{ best, sum.files, sum.bytes, best / zfe_ms });
    }
    try out.print("\n两轮取好的一轮（目录缓存已热）。资源管理器的“大小”列不显示文件夹大小，要在属性里逐个看；都不进入目录联接，打不开的文件夹跳过。\n", .{});
    try out.flush();
}

// ---------------------------------------------------------------- 18. 搜索文件内容

/// 对照：FindFirstFileExW 递归，每个文件 CreateFileW + 整个读进来再找（单线程）。
fn contentFindRec(gpa: std.mem.Allocator, pb: *PathBuf, nd: *const core.contentmatch.Needles, buf: []u8, found: *usize) void {
    const base = pb.len;
    pb.push(L("*"));
    var fd: win32.WIN32_FIND_DATAW = undefined;
    const h = win32.FindFirstFileExW(pb.z(), win32.FindExInfoBasic, &fd, win32.FindExSearchNameMatch, null, win32.FIND_FIRST_EX_LARGE_FETCH);
    pb.len = base;
    pb.buf[base] = 0;
    if (h == win32.INVALID_HANDLE_VALUE) return;
    defer _ = win32.FindClose(h);
    while (true) {
        const name = std.mem.sliceTo(&fd.cFileName, 0);
        if (!(name.len == 1 and name[0] == '.') and !(name.len == 2 and name[0] == '.' and name[1] == '.')) {
            const attrs: windows.FILE.ATTRIBUTE = @bitCast(fd.dwFileAttributes);
            pb.push(name);
            if (attrs.DIRECTORY) {
                if (!attrs.REPARSE_POINT) contentFindRec(gpa, pb, nd, buf, found);
            } else {
                const fh = win32.CreateFileW(pb.z(), win32.GENERIC_READ, win32.FILE_SHARE_ALL, null, win32.OPEN_EXISTING, 0, null);
                if (fh != win32.INVALID_HANDLE_VALUE) {
                    var got: u32 = 0;
                    if (win32.ReadFile(fh, buf.ptr, @intCast(buf.len), &got, null).toBool() and nd.findIn(buf[0..got])) found.* += 1;
                    windows.CloseHandle(fh);
                }
            }
            pb.len = base;
            pb.buf[base] = 0;
        }
        if (!win32.FindNextFileW(h, &fd).toBool()) break;
    }
}

fn benchContent(gpa: std.mem.Allocator, base: [:0]const u16) !void {
    // 4000 个 2 ~ 12 KiB 的文本文件分在 20 个文件夹里，其中 9 个含 “NeedleXyz42”（大小写不一，一个是 UTF-16LE）
    var root: PathBuf = .{};
    _ = root.set(base);
    root.push(L("csearch"));
    _ = win32.CreateDirectoryW(root.z(), null);
    var prng = std.Random.DefaultPrng.init(7);
    const rnd = prng.random();
    const words = [_][]const u8{ "alpha ", "beta ", "gamma ", "delta ", "needle ", "xyz ", "42 ", "lorem ", "ipsum ", "\n" };
    var text: [12 * 1024 + 64]u8 = undefined;
    var planted: usize = 0;
    var files: usize = 0;
    for (0..20) |d| {
        var dp: PathBuf = .{};
        _ = dp.set(root.slice());
        dp.pushAscii("d{d}", .{d});
        _ = win32.CreateDirectoryW(dp.z(), null);
        for (0..200) |f| {
            const want = 2 * 1024 + rnd.uintLessThan(usize, 10 * 1024);
            var n: usize = 0;
            while (n < want) {
                const w = words[rnd.uintLessThan(usize, words.len)];
                @memcpy(text[n..][0..w.len], w);
                n += w.len;
            }
            var fp: PathBuf = .{};
            _ = fp.set(dp.slice());
            fp.pushAscii("f{d}.txt", .{f});
            if ((d * 200 + f) % 500 == 123) {
                const tag = if (planted % 2 == 0) "NeedleXyz42" else "needlexyz42";
                @memcpy(text[n / 2 ..][0..tag.len], tag);
                planted += 1;
            }
            writeFileBytes(fp.z(), text[0..n]);
            files += 1;
        }
    }
    {
        // 一个 UTF-16LE 文件
        var fp: PathBuf = .{};
        _ = fp.set(root.slice());
        fp.push(L("unicode.txt"));
        const s = L("\u{FEFF}前面一些文字 NEEDLEXYZ42 后面");
        writeFileBytes(fp.z(), std.mem.sliceAsBytes(s));
        planted += 1;
        files += 1;
    }

    try out.print("\n### 18. 搜索文件内容（content:NeedleXyz42，{d} 个文本文件，{d} 个含这个词，其中一个是 UTF-16）\n\n", .{ files, planted });
    try out.print("| 做法 | 耗时 | 命中 | 相对 zfe |\n|---|---:|---:|---:|\n", .{});
    try out.flush();
    var m = (try core.search.Matcher.init(gpa, L("content:NeedleXyz42"))).?;
    defer m.deinit(gpa);
    var zfe_ms: f64 = 0;
    const Variant = struct { label: []const u8, threads: u32 };
    for ([_]Variant{
        .{ .label = "**zfe：NT 枚举 + 多线程，相对句柄打开、分块读、找到就停**", .threads = 0 },
        .{ .label = "zfe：同上，单线程", .threads = 1 },
    }, 0..) |v, vi| {
        var best: f64 = std.math.inf(f64);
        var hits: usize = 0;
        for (0..2) |_| {
            var ntb: [4200]u16 = undefined;
            var sink: search.Sink = .{ .hwnd = null, .msg = 0, .gen = 0 };
            defer sink.batch.deinit(gpa);
            var never: std.atomic.Value(u32) = .init(0);
            const t0 = qpc();
            try search.run(gpa, toNt(&ntb, root.slice()), &m, &sink, .{ .current = &never, .mine = 0 }, v.threads);
            best = @min(best, msSince(t0));
            hits = sink.batch.len();
        }
        if (vi == 0) zfe_ms = best;
        try out.print("| {s} | {d:.0} ms | {d} | {d:.2}× |\n", .{ v.label, best, hits, best / zfe_ms });
        try out.flush();
    }
    {
        const nd = contentsearch.needles(m.filter.content);
        const buf = try gpa.alloc(u8, 64 * 1024);
        defer gpa.free(buf);
        var best: f64 = std.math.inf(f64);
        var hits: usize = 0;
        for (0..2) |_| {
            hits = 0;
            var pb: PathBuf = .{};
            _ = pb.set(root.slice());
            const t0 = qpc();
            contentFindRec(gpa, &pb, &nd, buf, &hits);
            best = @min(best, msSince(t0));
        }
        try out.print("| FindFirstFileExW 递归 + 每个文件 CreateFileW / ReadFile，单线程 | {d:.0} ms | {d} | {d:.2}× |\n", .{ best, hits, best / zfe_ms });
    }
    try out.print("\n两轮取好的一轮（文件已在缓存里）。这一节只和 Win32 的常规写法对比（资源管理器搜内容走 Windows Search）。\n", .{});
    try out.flush();
}

// ---------------------------------------------------------------- 19. 列出 \\server 上的共享

fn benchShares(gpa: std.mem.Allocator) !void {
    const server = L("\\\\localhost");
    try out.print("\n### 19. 打开 \\\\localhost：列出这台计算机上的共享文件夹\n\n", .{});
    try out.print("| 做法 | 耗时 | 项数 | 相对 zfe |\n|---|---:|---:|---:|\n", .{});
    try out.flush();
    const rounds = 10;
    var zfe_ms: f64 = 0;
    {
        var best: f64 = std.math.inf(f64);
        var count: usize = 0;
        var code: u32 = 0;
        var failed = false;
        for (0..rounds + 1) |r| {
            var arena: std.heap.ArenaAllocator = .init(gpa);
            defer arena.deinit();
            var shares: std.ArrayList(netshare.Share) = .empty;
            const t0 = qpc();
            netshare.list(arena.allocator(), server, &shares, &code) catch {
                failed = true;
                break;
            };
            const ms = msSince(t0);
            if (r > 0) best = @min(best, ms); // 第一轮只预热
            count = shares.items.len;
        }
        if (failed) {
            try out.print("| **NetShareEnum 级别 1（zfe）** | 失败（错误 {d}） | | |\n", .{code});
            zfe_ms = 0;
        } else {
            zfe_ms = best;
            try out.print("| **NetShareEnum 级别 1（zfe）** | {d:.2} ms | {d} | 1.00× |\n", .{ best, count });
        }
        try out.flush();
    }
    {
        var best: f64 = std.math.inf(f64);
        var count: usize = 0;
        var err: ?anyerror = null;
        for (0..rounds + 1) |r| {
            var list: core.entries.List = .{};
            defer list.deinit(gpa);
            const t0 = qpc();
            enumShell(gpa, server, &list) catch |e| {
                err = e;
                break;
            };
            const ms = msSince(t0);
            if (r > 0) best = @min(best, ms);
            count = list.len();
        }
        if (err) |e| {
            try out.print("| IShellFolder::EnumObjects（资源管理器） | 失败（{t}） | | |\n", .{e});
        } else if (zfe_ms > 0) {
            try out.print("| IShellFolder::EnumObjects（资源管理器） | {d:.2} ms | {d} | {d:.1}× |\n", .{ best, count, best / zfe_ms });
        } else {
            try out.print("| IShellFolder::EnumObjects（资源管理器） | {d:.2} ms | {d} | |\n", .{ best, count });
        }
    }
    try out.print("\n各 {d} 轮取最快（第一轮预热不计）。zfe 的项数含 C$、ADMIN$ 这类管理共享（列表里标成隐藏项）；Shell 只给普通共享，只取名字。\n", .{rounds});
    try out.flush();
}

// ---------------------------------------------------------------- 20. tar.gz

/// 第 1 次的耗时和之后几次里最快的（Shell 打开压缩包会在进程里缓存，只看最快的不公平）。
const FirstBest = struct {
    first: f64 = 0,
    best: f64 = std.math.inf(f64),
    n: usize = 0,

    fn add(fb: *FirstBest, ms: f64) void {
        if (fb.n == 0) fb.first = ms else fb.best = @min(fb.best, ms);
        fb.n += 1;
    }
};

/// 表格里 Shell 打开压缩包那一行：第 1 次 + 之后 3 次里最快的。
fn shellOpenRow(gpa: std.mem.Allocator, path: [:0]const u16, kind: []const u8) !void {
    var t: FirstBest = .{};
    var cnt: usize = 0;
    for (0..4) |_| {
        var list: core.entries.List = .{};
        defer list.deinit(gpa);
        const t0 = qpc();
        enumShell(gpa, path, &list) catch |e| {
            try out.print("| Shell：IShellFolder 枚举（Windows 11 23H2 起资源管理器能打开 {s}） | 这台系统不支持（{t}） | | |\n", .{ kind, e });
            return;
        };
        t.add(msSince(t0));
        cnt = list.len();
    }
    try out.print("| Shell：IShellFolder 枚举（Windows 11 23H2 起资源管理器能打开 {s}） | {d:.1} ms | {d:.1} ms | {d} |\n", .{ kind, t.first, t.best, cnt });
}

const PROCESS_INFORMATION = extern struct { hProcess: windows.HANDLE, hThread: windows.HANDLE, dwProcessId: u32, dwThreadId: u32 };
extern "kernel32" fn CreateProcessW(?[*:0]const u16, [*:0]u16, ?*anyopaque, ?*anyopaque, win32.BOOL, u32, ?*anyopaque, ?[*:0]const u16, *windows.STARTUPINFOW, *PROCESS_INFORMATION) callconv(.winapi) win32.BOOL;
extern "kernel32" fn WaitForSingleObject(windows.HANDLE, u32) callconv(.winapi) u32;
extern "kernel32" fn GetExitCodeProcess(windows.HANDLE, *u32) callconv(.winapi) win32.BOOL;
const CREATE_NO_WINDOW: u32 = 0x08000000;
const INFINITE: u32 = 0xFFFFFFFF;

/// 跑一个命令行（不开窗口），等它结束，返回退出码。
fn runCmd(cmdline: []const u16) !u32 {
    var buf: [2048]u16 = undefined;
    if (cmdline.len >= buf.len) return error.NameTooLong;
    @memcpy(buf[0..cmdline.len], cmdline);
    buf[cmdline.len] = 0;
    var si: windows.STARTUPINFOW = std.mem.zeroes(windows.STARTUPINFOW);
    si.cb = @sizeOf(windows.STARTUPINFOW);
    var pi: PROCESS_INFORMATION = undefined;
    if (!CreateProcessW(null, buf[0..cmdline.len :0], null, null, .FALSE, CREATE_NO_WINDOW, null, null, &si, &pi).toBool()) return error.SpawnFailed;
    defer windows.CloseHandle(pi.hProcess);
    windows.CloseHandle(pi.hThread);
    _ = WaitForSingleObject(pi.hProcess, INFINITE);
    var code: u32 = 0;
    _ = GetExitCodeProcess(pi.hProcess, &code);
    return code;
}

fn benchTar(gpa: std.mem.Allocator, base: [:0]const u16) !void {
    try out.print("\n### 20. tar.gz：打开、全部解压\n\n", .{});
    var envbuf: [1024]u16 = undefined;
    const n = GetEnvironmentVariableW(L("ZFE_BENCH_TGZ"), &envbuf, envbuf.len);
    if (n == 0 or n >= envbuf.len) {
        try out.print("（跳过：没有设置 ZFE_BENCH_TGZ）\n", .{});
        return;
    }
    envbuf[n] = 0;
    const tp = envbuf[0..n :0];

    var open_t: FirstBest = .{};
    var total: usize = 0;
    var root_n: usize = 0;
    for (0..4) |_| {
        const t0 = qpc();
        const a = try ziparchive.Archive.open(gpa, tp);
        var list: core.entries.List = .{};
        try a.listDir(gpa, &.{}, &list);
        open_t.add(msSince(t0));
        total = a.entries.len;
        root_n = list.len();
        list.deinit(gpa);
        a.close();
    }
    try out.print("压缩包里共 {d} 个条目。Shell 打开压缩包会在进程里留缓存，所以第 1 次和之后分开列。\n\n", .{total});
    try out.print("| 打开 tar.gz、列出根文件夹 | 第 1 次 | 之后最快（3 次） | 根下条目 |\n|---|---:|---:|---:|\n", .{});
    try out.print("| **zfe：整个解到内存（自写 DEFLATE 解码）+ std.tar 解析条目头** | {d:.1} ms | {d:.1} ms | {d} |\n", .{ open_t.first, open_t.best, root_n });
    try shellOpenRow(gpa, tp, "tar");
    try out.flush();
    try gunzipRows(gpa, tp);

    const cpus = @min(16, std.Thread.getCpuCount() catch 4);
    var counts: [3]TreeCount = .{ .{}, .{}, .{} };
    const ok = try extractRounds(gpa, base, tp, &.{
        .{ .name = "**zfe：解到内存后多线程写文件**", .threads = cpus, .dir = L("tgz-ours") },
        .{ .name = "zfe：单线程", .threads = 1, .dir = L("tgz-ours1") },
        .{ .name = "Windows 自带 tar.exe（bsdtar / libarchive，资源管理器打开 tar 用的同一个库）", .threads = 0, .dir = L("tgz-bsdtar") },
    }, tarCmd, &counts);
    try out.print("\n检查：解出的文件数和字节数{s}。\n", .{if (ok) "一致" else "不一致"});
    try out.flush();
}

/// 整个文件读进内存。
fn readWholeFile(gpa: std.mem.Allocator, path: [:0]const u16) ![]u8 {
    const h = win32.CreateFileW(path, win32.GENERIC_READ, 1, null, win32.OPEN_EXISTING, win32.FILE_FLAG_SEQUENTIAL_SCAN, null);
    if (h == win32.INVALID_HANDLE_VALUE) return error.OpenFailed;
    defer _ = windows.CloseHandle(h);
    var bytes: std.ArrayList(u8) = .empty;
    errdefer bytes.deinit(gpa);
    var buf: [1 << 16]u8 = undefined;
    while (true) {
        var got: u32 = 0;
        if (!win32.ReadFile(h, &buf, buf.len, &got, null).toBool()) return error.ReadFailed;
        if (got == 0) break;
        try bytes.appendSlice(gpa, buf[0..got]);
    }
    return bytes.toOwnedSlice(gpa);
}

/// 标准库解开（可能多个成员的）gzip：zfe 换成自写解码器之前的做法。
fn stdGunzip(gpa: std.mem.Allocator, bytes: []const u8, limit: usize) ![]u8 {
    var in: std.Io.Reader = .fixed(bytes);
    const window = try gpa.alloc(u8, std.compress.flate.max_window_len);
    defer gpa.free(window);
    var outl: std.ArrayList(u8) = .empty;
    errdefer outl.deinit(gpa);
    while (true) {
        var d: std.compress.flate.Decompress = .init(&in, .gzip, window);
        const part = try d.reader.allocRemaining(gpa, .limited(limit - outl.items.len));
        defer gpa.free(part);
        try outl.appendSlice(gpa, part);
        const rest = in.buffered();
        if (rest.len < 2 or rest[0] != 0x1F or rest[1] != 0x8B) break;
    }
    return outl.toOwnedSlice(gpa);
}

/// gzip 解压单独比：自写 DEFLATE 解码器 vs Zig 标准库（文件已在内存里，只算解压 + 校验）。
fn gunzipRows(gpa: std.mem.Allocator, path: [:0]const u16) !void {
    const bytes = try readWholeFile(gpa, path);
    defer gpa.free(bytes);
    const limit: usize = 4 << 30;
    var best: [2]f64 = .{ std.math.inf(f64), std.math.inf(f64) };
    var hashes: [2]u64 = .{ 0, 1 };
    var len: usize = 0;
    for (0..3) |_| {
        for (0..2) |k| {
            const t0 = qpc();
            const r = if (k == 0) try core.inflate.gunzip(gpa, bytes, limit) else try stdGunzip(gpa, bytes, limit);
            best[k] = @min(best[k], msSince(t0));
            hashes[k] = std.hash.Wyhash.hash(0, r);
            len = r.len;
            gpa.free(r);
        }
    }
    const mbs = struct {
        fn f(n: usize, ms: f64) f64 {
            return @as(f64, @floatFromInt(n)) / (1 << 20) / (ms / 1000);
        }
    }.f;
    try out.print("\n只算 gzip 解压（{d} 字节解开成 {d} 字节，文件已在内存里，3 次取最快）：\n\n| 做法 | 耗时 | 吞吐 |\n|---|---:|---:|\n", .{ bytes.len, len });
    try out.print("| **zfe 自写 DEFLATE 解码（整块输出、64 位位缓冲、查表）+ CRC32（PCLMULQDQ：{s}）** | {d:.1} ms | {d:.0} MiB/s |\n", .{ if (core.crc32.usesClmul()) "用上了" else "没用上，查表", best[0], mbs(len, best[0]) });
    try out.print("| Zig 标准库 std.compress.flate（流式，64 KiB 窗口） | {d:.1} ms | {d:.0} MiB/s |\n", .{ best[1], mbs(len, best[1]) });
    try out.print("\n检查：两边解出的内容{s}，自写快 {d:.2} 倍。\n", .{ if (hashes[0] == hashes[1]) "一致" else "不一致", best[1] / best[0] });
    try out.flush();
}

const ExtractVariant = struct {
    name: []const u8,
    /// 0 = 外部命令（tar.exe / 7z.exe）
    threads: usize,
    dir: []const u16,
};

fn tarCmd(gpa: std.mem.Allocator, cmd: *std.ArrayList(u16), arc: []const u16, dir: []const u16) !void {
    try cmd.appendSlice(gpa, L("tar.exe -xzf \""));
    try cmd.appendSlice(gpa, arc);
    try cmd.appendSlice(gpa, L("\" -C \""));
    try cmd.appendSlice(gpa, dir);
    try cmd.appendSlice(gpa, L("\""));
}

fn sevenCmd(gpa: std.mem.Allocator, cmd: *std.ArrayList(u16), arc: []const u16, dir: []const u16) !void {
    try cmd.appendSlice(gpa, L("\"C:\\Program Files\\7-Zip\\7z.exe\" x -y -bso0 -bsp0 \"-o"));
    try cmd.appendSlice(gpa, dir);
    try cmd.appendSlice(gpa, L("\" \""));
    try cmd.appendSlice(gpa, arc);
    try cmd.appendSlice(gpa, L("\""));
}

/// 全部解压的对比：每种做法轮流跑 3 轮（每轮先把上一轮解出来的删掉，不计时），
/// 报第 1 次和之后最快的一次。只跑一次的话，先跑的那个吃亏（压缩包还没进缓存、杀毒软件刚开始扫）。
/// 返回解出的文件数、字节数是否都和最后一个（外部工具）一致。
fn extractRounds(
    gpa: std.mem.Allocator,
    base: [:0]const u16,
    arc: [:0]const u16,
    variants: []const ExtractVariant,
    comptime buildCmd: fn (std.mem.Allocator, *std.ArrayList(u16), []const u16, []const u16) anyerror!void,
    counts: []TreeCount,
) !bool {
    try out.print("\n| 全部解压 | 第 1 次 | 之后最快（2 次） | 文件 | 字节 |\n|---|---:|---:|---:|---:|\n", .{});
    var times: [4]FirstBest = @splat(.{});
    var failed: [4]bool = @splat(false);
    for (0..3) |round| {
        for (variants, 0..) |v, vi| {
            var d: PathBuf = .{};
            _ = d.set(base);
            d.push(v.dir);
            if (round > 0) {
                counts[vi] = .{};
                if (win32.GetFileAttributesW(d.z()) != win32.INVALID_FILE_ATTRIBUTES) delZfe(0, .posix)(gpa, d.z()) catch {};
            }
            if (v.threads == 0) {
                _ = win32.CreateDirectoryW(d.z(), null); // tar.exe -C 要求目录已经存在
                var cmd: std.ArrayList(u16) = .empty;
                defer cmd.deinit(gpa);
                try buildCmd(gpa, &cmd, arc, d.slice());
                const t0 = qpc();
                const code = runCmd(cmd.items) catch 999;
                times[vi].add(msSince(t0));
                if (code != 0) failed[vi] = true;
            } else {
                const t0 = qpc();
                const a = try ziparchive.Archive.open(gpa, arc);
                defer a.close();
                var stats: ziparchive.Stats = .{};
                try ziparchive.extract(gpa, a, &.{}, &.{}, d.slice(), v.threads, &stats);
                times[vi].add(msSince(t0));
            }
            if (round == 2) countTree(gpa, d.slice(), &counts[vi]);
        }
    }
    for (variants, 0..) |v, vi| {
        var tb: [16]u8 = undefined;
        const thr = if (v.threads == 0) "" else std.fmt.bufPrint(&tb, "（{d} 线程，含打开）", .{v.threads}) catch "";
        try out.print("| {s}{s}{s} | {d:.0} ms | {d:.0} ms | {d} | {d} |\n", .{ v.name, thr, if (failed[vi]) "（报错）" else "", times[vi].first, times[vi].best, counts[vi].files, counts[vi].bytes });
    }
    try out.flush();
    const last = variants.len - 1;
    for (0..variants.len) |i| {
        if (counts[i].files != counts[last].files or counts[i].bytes != counts[last].bytes) return false;
    }
    return true;
}

/// 第 21 节：7z（7-Zip 默认设置压的，LZMA2 固实）。zfe 自写的 LZMA2 解码器 vs 7-Zip 自己的 7z.exe、Shell。
fn benchSeven(gpa: std.mem.Allocator, base: [:0]const u16) !void {
    try out.print("\n### 21. 7z：打开、全部解压\n\n", .{});
    var envbuf: [1024]u16 = undefined;
    const n = GetEnvironmentVariableW(L("ZFE_BENCH_7Z"), &envbuf, envbuf.len);
    if (n == 0 or n >= envbuf.len) {
        try out.print("（跳过：没有设置 ZFE_BENCH_7Z）\n", .{});
        return;
    }
    envbuf[n] = 0;
    const sp = envbuf[0..n :0];

    var open_t: FirstBest = .{};
    var total: usize = 0;
    var root_n: usize = 0;
    var folders: usize = 0;
    var unpacked: u64 = 0;
    for (0..4) |_| {
        const t0 = qpc();
        const a = try ziparchive.Archive.open(gpa, sp);
        var list: core.entries.List = .{};
        try a.listDir(gpa, &.{}, &list);
        open_t.add(msSince(t0));
        total = a.entries.len;
        root_n = list.len();
        folders = a.seven.?.folders.len;
        unpacked = 0;
        for (a.seven.?.folders) |f| unpacked += f.unpackSize();
        list.deinit(gpa);
        a.close();
    }
    try out.print("压缩包里共 {d} 个条目，{d} 个解压单元（7z 的“文件夹”），解开后 {d} 字节。\n\n", .{ total, folders, unpacked });
    try out.print("| 打开 7z、列出根文件夹 | 第 1 次 | 之后最快（3 次） | 根下条目 |\n|---|---:|---:|---:|\n", .{});
    try out.print("| **zfe：只读头（头是 LZMA 压缩的，自写解码器解开）** | {d:.2} ms | {d:.2} ms | {d} |\n", .{ open_t.first, open_t.best, root_n });
    try shellOpenRow(gpa, sp, "7z");
    try out.flush();

    const cpus = @min(16, std.Thread.getCpuCount() catch 4);
    var counts: [3]TreeCount = .{ .{}, .{}, .{} };
    const seven_exe = L("C:\\Program Files\\7-Zip\\7z.exe");
    const have7 = win32.GetFileAttributesW(seven_exe) != win32.INVALID_FILE_ATTRIBUTES;
    const all = [_]ExtractVariant{
        .{ .name = "**zfe：自写 LZMA2 解到内存，多线程写文件**", .threads = cpus, .dir = L("7z-ours") },
        .{ .name = "zfe：单线程", .threads = 1, .dir = L("7z-ours1") },
        .{ .name = "7-Zip 自己的 7z.exe x（默认多线程）", .threads = 0, .dir = L("7z-7zip") },
    };
    const ok = try extractRounds(gpa, base, sp, if (have7) &all else all[0..2], sevenCmd, &counts);
    if (!have7) try out.print("| 7-Zip 7z.exe | 这台机器没装 | | | |\n", .{});
    try out.print("\n检查：解出的文件数和字节数{s}。\n", .{if (!have7) "只比了两种 zfe" else if (ok) "和 7-Zip 一致" else "和 7-Zip 不一致"});
    try out.flush();
}

/// 第 22 节：解开 .tar.xz 的压缩层，自写 xz 解码（多块并行）对比 Zig 标准库 std.compress.xz。
fn benchXz(gpa: std.mem.Allocator) !void {
    try out.print("\n### 22. xz 解压：自写解码器 vs Zig 标准库\n\n", .{});
    var envbuf: [1024]u16 = undefined;
    const n = GetEnvironmentVariableW(L("ZFE_BENCH_TXZ"), &envbuf, envbuf.len);
    if (n == 0 or n >= envbuf.len) {
        try out.print("（跳过：没有设置 ZFE_BENCH_TXZ）\n", .{});
        return;
    }
    envbuf[n] = 0;
    const h = win32.CreateFileW(envbuf[0..n :0], win32.GENERIC_READ, 1, null, win32.OPEN_EXISTING, win32.FILE_FLAG_SEQUENTIAL_SCAN, null);
    if (h == win32.INVALID_HANDLE_VALUE) return error.OpenFailed;
    var bytes: std.ArrayList(u8) = .empty;
    defer bytes.deinit(gpa);
    {
        defer _ = windows.CloseHandle(h);
        var buf: [1 << 16]u8 = undefined;
        while (true) {
            var got: u32 = 0;
            if (!win32.ReadFile(h, &buf, buf.len, &got, null).toBool()) return error.ReadFailed;
            if (got == 0) break;
            try bytes.appendSlice(gpa, buf[0..got]);
        }
    }
    const cpus = @min(16, std.Thread.getCpuCount() catch 4);
    const limit: usize = 4 << 30;
    var want_len: usize = 0;
    var want_hash: u64 = 0;
    {
        var in: std.Io.Reader = .fixed(bytes.items);
        var d = try std.compress.xz.Decompress.init(&in, gpa, &.{});
        defer d.deinit();
        const ref = try d.reader.allocRemaining(gpa, .limited(limit));
        defer gpa.free(ref);
        want_len = ref.len;
        want_hash = std.hash.Wyhash.hash(0, ref);
    }
    const check_type = bytes.items[bytes.items.len - 3] & 0x0F;
    try out.print("压缩 {d} 字节，解开后 {d} 字节（7-Zip 多线程打包），校验类型 {d}（1 = CRC32，4 = CRC64，10 = SHA-256）。\n\n", .{ bytes.items.len, want_len, check_type });
    {
        const buf = try gpa.alloc(u8, want_len);
        defer gpa.free(buf);
        @memset(buf, 0x5A);
        const t0 = qpc();
        const c = core.xz.crc64(buf);
        const m64 = msSince(t0);
        const t1 = qpc();
        const c2 = core.crc32.hash(buf);
        const m32 = msSince(t1);
        const t1b = qpc();
        var tc: core.crc32.Crc32 = .{};
        tc.updateTable(buf);
        const c2b = tc.final();
        const m32t = msSince(t1b);
        const t2 = qpc();
        const c3 = std.hash.Crc32.hash(buf);
        const m32std = msSince(t2);
        try out.print("单算校验：CRC64（自写 slicing-by-8）{d:.1} ms；CRC32 自写 {s} {d:.1} ms，自写只查表（slicing-by-16）{d:.1} ms，标准库 std.hash.Crc32 {d:.1} ms（{s}）。\n\n", .{ m64, if (core.crc32.usesClmul()) "PCLMULQDQ 折叠" else "（这台机器没有 PCLMULQDQ，也是查表）", m32, m32t, m32std, if (c2 == c3 and c2b == c3) "结果一致" else "结果不一致" });
        std.mem.doNotOptimizeAway(c);
    }
    try out.print("| 解开整个 xz | 耗时 | 结果 |\n|---|---:|---|\n", .{});
    const Variant = struct { name: []const u8, threads: usize };
    const variants = [_]Variant{
        .{ .name = "**zfe：自写 xz / LZMA2，块并行**", .threads = cpus },
        .{ .name = "zfe：自写，单线程", .threads = 1 },
        .{ .name = "Zig 标准库 std.compress.xz", .threads = 0 },
    };
    for (variants) |v| {
        var best: f64 = std.math.inf(f64);
        var same = true;
        for (0..3) |_| {
            const t0 = qpc();
            const got = if (v.threads == 0) blk: {
                var in: std.Io.Reader = .fixed(bytes.items);
                var d = try std.compress.xz.Decompress.init(&in, gpa, &.{});
                defer d.deinit();
                break :blk try d.reader.allocRemaining(gpa, .limited(limit));
            } else try core.xz.decompress(gpa, gpa, bytes.items, limit, v.threads);
            best = @min(best, msSince(t0));
            same = same and got.len == want_len and std.hash.Wyhash.hash(0, got) == want_hash;
            gpa.free(got);
        }
        try out.print("| {s} | {d:.1} ms | {s} |\n", .{ v.name, best, if (same) "和标准库一致" else "**不一致**" });
    }
    try out.flush();
}

/// `zfe-bench --list <压缩包>`：用 zfe 自己的代码打开压缩包，打印每个条目（端到端测试出错时用来看原因）。
fn listArchive(gpa: std.mem.Allocator, path8: []const u8) !void {
    const wpath = try std.unicode.utf8ToUtf16LeAllocZ(gpa, path8);
    defer gpa.free(wpath);
    const a = ziparchive.Archive.open(gpa, wpath) catch |e| {
        try out.print("打不开：{t}\n", .{e});
        try out.flush();
        return;
    };
    defer a.close();
    try out.print("{d} 个条目\n", .{a.entries.len});
    for (a.entries) |e| {
        var buf: [1024]u8 = undefined;
        const n = std.unicode.utf16LeToUtf8(&buf, e.name) catch 0;
        try out.print("{s}{s}  {d}\n", .{ buf[0..n], if (e.dir) "\\" else "", e.size });
    }
    try out.flush();
}

// ---------------------------------------------------------------- 23. 此电脑：卷标和容量

fn benchVolumes() !void {
    try out.print("\n### 23. 此电脑：读卷标、总容量、可用空间\n\n", .{});
    try out.print("| 驱动器 | zfe：打开根目录一次 + NtQueryVolumeInformationFile ×2 | GetVolumeInformationW + GetDiskFreeSpaceExW | 相对 zfe | 结果 |\n|---|---:|---:|---:|---|\n", .{});
    const mask = win32.GetLogicalDrives();
    const rounds = 2000;
    for (0..26) |l| {
        if (mask & (@as(u32, 1) << @intCast(l)) == 0) continue;
        const letter: u16 = 'A' + @as(u16, @intCast(l));
        const root = [_:0]u16{ letter, ':', '\\' };
        if (win32.GetDriveTypeW(&root) != win32.DRIVE_FIXED) continue; // 只量本机硬盘（光驱、网络盘时间不稳）
        const a0 = volinfo.query(letter) orelse continue;
        const b0 = volinfo.queryWin32(letter) orelse continue;
        var best_nt: f64 = std.math.inf(f64);
        var best_w: f64 = std.math.inf(f64);
        // 两种做法交替跑 5 轮，各取最快的一轮
        for (0..5) |_| {
            var t0 = qpc();
            for (0..rounds) |_| std.mem.doNotOptimizeAway(volinfo.query(letter));
            best_nt = @min(best_nt, msSince(t0));
            t0 = qpc();
            for (0..rounds) |_| std.mem.doNotOptimizeAway(volinfo.queryWin32(letter));
            best_w = @min(best_w, msSince(t0));
        }
        const same = a0.total == b0.total and std.mem.eql(u16, a0.labelSlice(), b0.labelSlice());
        const us_nt = best_nt * 1000 / rounds;
        const us_w = best_w * 1000 / rounds;
        try out.print("| {c}: | {d:.1} µs | {d:.1} µs | {d:.2}× | {s} |\n", .{ @as(u8, @intCast(letter)), us_nt, us_w, us_w / us_nt, if (same) "卷标、总容量一致" else "不一致" });
    }
    try out.print("\n每次的平均耗时（{d} 次一轮，5 轮取最快）。界面用的是 zfe 的做法（`platform/win/volinfo.zig`），在后台线程里取。\n", .{rounds});
    try out.flush();
}

// ---------------------------------------------------------------- 24. 空白处右键“新建”子菜单

/// 资源管理器的“新建”子菜单（CLSID_NewMenu）：建对象、QueryContextMenu、弹出时填子菜单（WM_INITMENUPOPUP）
/// 各要多久，子菜单里有哪些项。界面直接用它（里面有“快捷方式”向导等处理程序，自己读注册表做不全），
/// 这一节只是量一下它会不会拖慢右键菜单，顺便在 CI 里确认子菜单真的填出来了。
fn benchNewMenu(base: [:0]const u16) !void {
    try out.print("\n### 24. 空白处右键菜单的“新建”子菜单（CLSID_NewMenu）\n\n", .{});
    try out.flush();
    var items: usize = 0;
    var names: [24][64]u8 = undefined;
    var name_lens: [24]usize = @splat(0);
    var best_create: f64 = std.math.inf(f64);
    var best_query: f64 = std.math.inf(f64);
    var best_fill: f64 = std.math.inf(f64);
    var first_total: f64 = 0;
    for (0..6) |round| {
        const t0 = qpc();
        const cm = shell.newMenu(base.ptr) catch |e| {
            try out.print("建不出来：{t}（HRESULT 0x{x}）\n", .{ e, @as(u32, @bitCast(com.last_hr)) });
            try out.flush();
            return;
        };
        defer cm.release();
        const t1 = qpc();
        const menu = win32.CreatePopupMenu() orelse return;
        defer _ = win32.DestroyMenu(menu);
        cm.queryContextMenu(menu, 1, 0x7FFF, shell.CMF_NORMAL) catch |e| {
            try out.print("QueryContextMenu 失败：{t}\n", .{e});
            try out.flush();
            return;
        };
        const t2 = qpc();
        var h: shell.IContextMenu.Handler = .init(cm);
        defer h.deinit();
        const sub = win32.GetSubMenu(menu, 0) orelse {
            try out.print("QueryContextMenu 之后没有子菜单（顶层 {d} 项）\n", .{win32.GetMenuItemCount(menu)});
            try out.flush();
            return;
        };
        _ = h.handle(win32.WM_INITMENUPOPUP, @intFromPtr(sub), 0);
        const t3 = qpc();
        if (round == 0) {
            first_total = msSince(t0);
            items = @intCast(@max(0, win32.GetMenuItemCount(sub)));
            for (0..@min(items, names.len)) |i| {
                var w: [64]u16 = undefined;
                const n = win32.GetMenuStringW(sub, @intCast(i), &w, w.len, win32.MF_BYPOSITION);
                if (n <= 0) continue;
                name_lens[i] = std.unicode.utf16LeToUtf8(&names[i], w[0..@intCast(n)]) catch 0;
            }
        } else {
            best_create = @min(best_create, msBetween(t0, t1));
            best_query = @min(best_query, msBetween(t1, t2));
            best_fill = @min(best_fill, msBetween(t2, t3));
        }
    }
    try out.print("| 步骤 | 耗时（5 轮取最快） |\n|---|---:|\n", .{});
    try out.print("| CoCreateInstance + IShellExtInit::Initialize | {d:.2} ms |\n| QueryContextMenu | {d:.2} ms |\n| 弹出时填子菜单 | {d:.2} ms |\n", .{ best_create, best_query, best_fill });
    try out.print("\n第一次（冷）一共 {d:.1} ms。子菜单 {d} 项：", .{ first_total, items });
    for (0..@min(items, names.len)) |i| {
        if (name_lens[i] == 0) continue;
        try out.print("{s}「{s}」", .{ if (i == 0) "" else "、", names[i][0..name_lens[i]] });
    }
    try out.print("\n", .{});
    try out.flush();
}

// ---------------------------------------------------------------- 25. 导航窗格的云盘

/// 导航窗格里的云盘（OneDrive 等）：zfe 按微软给云存储提供程序的文档直接读注册表（cloudroots.zig）；
/// 资源管理器是枚举桌面外壳文件夹里要进导航窗格的项（SHCONTF_NAVIGATION_ENUM），云盘是其中一部分。
/// 两边各跑一遍，列出拿到的项，再比耗时。
fn benchCloudRoots() !void {
    try out.print("\n### 25. 导航窗格的云盘（OneDrive 等）\n\n", .{});
    try out.flush();
    const gpa = std.heap.page_allocator;
    var roots = try cloudroots.list(gpa);
    try out.print("zfe 读到 {d} 个云盘", .{roots.items.len});
    for (roots.items, 0..) |r, i| try out.print("{s}「{f}」", .{ if (i == 0) "：" else "、", std.unicode.fmtUtf16Le(r.label) });
    try out.print("\n\n", .{});
    roots.deinit(gpa);

    var names: std.ArrayList(u8) = .empty;
    defer names.deinit(gpa);
    var shell_items: usize = 0;
    var best_reg: f64 = std.math.inf(f64);
    var best_shell: f64 = std.math.inf(f64);
    const rounds = 20;
    for (0..5) |round| {
        var t0 = qpc();
        for (0..rounds) |_| {
            var rs = try cloudroots.list(gpa);
            rs.deinit(gpa);
        }
        best_reg = @min(best_reg, msSince(t0));
        t0 = qpc();
        for (0..rounds) |k| {
            const n = shellNavItems(if (round == 0 and k == 0) &names else null) catch |e| {
                try out.print("桌面外壳文件夹枚举失败：{t}\n", .{e});
                try out.flush();
                return;
            };
            if (round == 0 and k == 0) shell_items = n;
        }
        best_shell = @min(best_shell, msSince(t0));
    }
    try out.print("资源管理器的枚举拿到 {d} 项：{s}\n\n", .{ shell_items, names.items });
    try out.print("| 做法 | 每次（{d} 次一轮，5 轮取最快） |\n|---|---:|\n", .{rounds});
    try out.print("| zfe：读注册表（NameSpace + CLSID） | {d:.3} ms |\n", .{best_reg / rounds});
    try out.print("| SHGetDesktopFolder + EnumObjects(SHCONTF_NAVIGATION_ENUM) + GetDisplayNameOf | {d:.3} ms |\n", .{best_shell / rounds});
    try out.flush();
}

/// 资源管理器导航窗格顶层项的枚举；`names` 不为 null 时把显示名用“、”连起来放进去。返回项数。
fn shellNavItems(names: ?*std.ArrayList(u8)) !usize {
    var desk: ?*shell.IShellFolder = null;
    try com.check(shell.SHGetDesktopFolder(&desk));
    defer desk.?.release();
    const e = try desk.?.enumObjects(shell.SHCONTF_FOLDERS | shell.SHCONTF_NAVIGATION_ENUM);
    defer e.release();
    var n: usize = 0;
    var buf: [16]?*shell.ITEMIDLIST = undefined;
    while (true) {
        const got = e.next(&buf);
        if (got == 0) break;
        for (buf[0..got]) |pidl| {
            defer win32.CoTaskMemFree(pidl);
            var sr: shell.STRRET = undefined;
            desk.?.getDisplayNameOf(pidl.?, shell.SHGDN_NORMAL, &sr) catch continue;
            var str: ?[*:0]u16 = null;
            if (shell.StrRetToStrW(&sr, pidl, &str) < 0) continue;
            defer win32.CoTaskMemFree(str);
            n += 1;
            if (names) |l| {
                if (l.items.len > 0) try l.appendSlice(std.heap.page_allocator, "、");
                var tmp: [256]u8 = undefined;
                const s8 = std.unicode.utf16LeToUtf8(&tmp, std.mem.span(str.?)[0..@min(std.mem.span(str.?).len, 80)]) catch 0;
                try l.appendSlice(std.heap.page_allocator, tmp[0..s8]);
            }
        }
    }
    return n;
}

// ---------------------------------------------------------------- 26. 快捷方式（.lnk）解析

/// “最近使用的文件”要把一堆 .lnk 解析成目标路径。zfe 按 MS-SHLLINK 自己解析（core/lnk.zig）；
/// 资源管理器那边是 IShellLink：CoCreateInstance + IPersistFile::Load + GetPath。
/// 先用 Shell 自己建 300 个快捷方式（一半中文名），两种做法各解析一遍，比结果、比耗时。
fn benchLnk(base: [:0]const u16) !void {
    try out.print("\n### 26. 快捷方式（.lnk）解析：最近使用的文件\n\n", .{});
    try out.flush();
    const gpa = std.heap.page_allocator;
    var dir_buf: PathBuf = .{};
    _ = dir_buf.set(base);
    dir_buf.pushAscii("lnk26", .{});
    const dir = dir_buf.z();
    _ = win32.CreateDirectoryW(dir, null);

    const n = 300;
    var lnks: std.ArrayList([:0]u16) = .empty;
    defer {
        for (lnks.items) |l| gpa.free(l);
        lnks.deinit(gpa);
    }
    var targets: std.ArrayList([]u16) = .empty;
    defer {
        for (targets.items) |t| gpa.free(t);
        targets.deinit(gpa);
    }
    for (0..n) |i| {
        var name_buf: [64]u8 = undefined;
        const tname = if (i % 2 == 0)
            std.fmt.bufPrint(&name_buf, "年度报告_{d}.txt", .{i}) catch unreachable
        else
            std.fmt.bufPrint(&name_buf, "file_{d}.txt", .{i}) catch unreachable;
        var tp: PathBuf = .{};
        _ = tp.set(dir);
        var tw: [64]u16 = undefined;
        tp.push(tw[0 .. std.unicode.utf8ToUtf16Le(&tw, tname) catch unreachable]);
        const h = win32.CreateFileW(tp.z(), win32.GENERIC_WRITE, 0, null, win32.CREATE_ALWAYS, 0, null);
        if (h != std.os.windows.INVALID_HANDLE_VALUE) _ = windows.CloseHandle(h);
        var lp: PathBuf = .{};
        _ = lp.set(dir);
        lp.pushAscii("link_{d}.lnk", .{i});
        if (!recent.createShell(lp.z(), tp.z())) {
            try out.print("Shell 建快捷方式失败（第 {d} 个）\n", .{i});
            try out.flush();
            return;
        }
        try lnks.append(gpa, try gpa.dupeSentinel(u16, lp.z(), 0));
        try targets.append(gpa, try gpa.dupe(u16, tp.z()));
    }

    const data = try gpa.alloc(u8, 64 * 1024);
    defer gpa.free(data);
    var out_a: [core.path.max_len]u16 = undefined;
    var out_b: [core.path.max_len]u16 = undefined;
    // 先比结果
    var same: usize = 0;
    var ours_ok: usize = 0;
    var shell_ok: usize = 0;
    for (lnks.items, targets.items) |l, t| {
        const a: ?[]const u16 = if (recent.readSmall(l, data)) |bytes| (if (core.lnk.parse(bytes, &out_a, recent.ansi)) |r| r.path else null) else null;
        const b = recent.resolveShell(l, &out_b);
        if (a != null) ours_ok += 1;
        if (b != null) shell_ok += 1;
        if (a != null and b != null and eqlNoCase(a.?, b.?) and eqlNoCase(a.?, t)) same += 1;
    }
    var best_ours: f64 = std.math.inf(f64);
    var best_shell: f64 = std.math.inf(f64);
    for (0..5) |_| {
        var t0 = qpc();
        for (lnks.items) |l| {
            if (recent.readSmall(l, data)) |bytes| std.mem.doNotOptimizeAway(core.lnk.parse(bytes, &out_a, recent.ansi));
        }
        best_ours = @min(best_ours, msSince(t0));
        t0 = qpc();
        for (lnks.items) |l| std.mem.doNotOptimizeAway(recent.resolveShell(l, &out_b));
        best_shell = @min(best_shell, msSince(t0));
    }
    try out.print("| {d} 个快捷方式（Shell 建的，一半中文名） | 耗时（5 轮取最快） | 解析出 | 相对 zfe |\n|---|---:|---:|---:|\n", .{n});
    try out.print("| **zfe：读文件 + 按 MS-SHLLINK 解析** | {d:.2} ms | {d} | 1.0× |\n", .{ best_ours, ours_ok });
    try out.print("| IShellLinkW：CoCreateInstance + IPersistFile::Load + GetPath | {d:.2} ms | {d} | {d:.1}× |\n", .{ best_shell, shell_ok, best_shell / best_ours });
    try out.print("\n检查：{d} / {d} 个两边解析出的路径一致，也和建快捷方式时给的目标一致。\n", .{ same, n });

    // 这台机器上真实的“最近使用的项目”
    const t0 = qpc();
    var items = try recent.list(gpa, true);
    defer items.deinit();
    try out.print("\n这台机器的“最近使用的项目”：列出 {d} 项（其中 {d} 个自己解析不了、退回了 IShellLink），用时 {d:.2} ms。\n", .{ items.items.len, items.shell_fallbacks, msSince(t0) });
    try out.flush();
}

fn eqlNoCase(a: []const u16, b: []const u16) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| {
        const lx = if (x >= 'A' and x <= 'Z') x + 32 else x;
        const ly = if (y >= 'A' and y <= 'Z') y + 32 else y;
        if (lx != ly) return false;
    }
    return true;
}

fn msBetween(a: i64, b: i64) f64 {
    var freq: i64 = 1;
    _ = ntdll.RtlQueryPerformanceFrequency(&freq);
    return @as(f64, @floatFromInt(b - a)) * 1000.0 / @as(f64, @floatFromInt(freq));
}

// ---------------------------------------------------------------- 27. 库（.library-ms）

/// 库：zfe 自己读 .library-ms（core/library.zig）+ SHGetKnownFolderPath / SHLoadIndirectString；
/// 资源管理器那边是 IShellLibrary::LoadLibraryFromItem + GetFolders（每个位置再 GetDisplayName）。
/// 先比这台机器上真实的库，再拿一个自己写的库文件（一个 knownfolder: 位置、两个普通路径位置）比，
/// 确认普通路径的 url 两边理解一致。
fn benchLibraries(base: [:0]const u16) !void {
    try out.print("\n### 27. 库（.library-ms）\n\n", .{});
    try out.flush();
    const gpa = std.heap.page_allocator;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    var libs = try libraries.list(gpa, false);
    defer libs.deinit();
    try out.print("这台机器上有 {d} 个库。\n\n| 库 | zfe 的名字 | Shell 的名字 | zfe 的位置 | Shell 的位置 | 一致 |\n|---|---|---|---:|---:|---|\n", .{libs.items.len});
    var all_same = true;
    for (libs.items) |l| {
        const fz = try a.dupeSentinel(u16, l.file, 0);
        const sl = libraries.shellLabel(a, fz);
        var sf: std.ArrayList([]u16) = .empty;
        const sok = libraries.shellFolders(a, fz, &sf);
        const name_same = sl != null and std.mem.eql(u16, sl.?, l.label);
        const folders_same = sok and sameSet(l.folders, sf.items);
        if (!(name_same and folders_same)) all_same = false;
        const base_name = l.file[(std.mem.lastIndexOfScalar(u16, l.file, '\\') orelse 0) + 1 ..];
        try out.print("| {f} | {f} | {f} | {d} | {s} | {s} |\n", .{
            std.unicode.fmtUtf16Le(base_name),
            std.unicode.fmtUtf16Le(l.label),
            std.unicode.fmtUtf16Le(sl orelse L("（取不到）")),
            l.folders.len,
            if (sok) try std.fmt.allocPrint(a, "{d}", .{sf.items.len}) else "失败",
            if (name_same and folders_same) "是" else if (!name_same and !folders_same) "名字、位置都不同" else if (!name_same) "名字不同" else "位置不同",
        });
        if (!folders_same) {
            for (l.folders) |f| try out.print("  - zfe：{f}\n", .{std.unicode.fmtUtf16Le(f)});
            for (sf.items) |f| try out.print("  - Shell：{f}\n", .{std.unicode.fmtUtf16Le(f)});
        }
    }
    try out.print("\n检查：{s}\n\n", .{if (all_same) "每个库的名字和位置两边都一致" else "有不一致的库（见上表）"});

    // 自己写一个库文件：Documents（knownfolder:）+ 两个普通文件夹
    var dir_buf: PathBuf = .{};
    _ = dir_buf.set(base);
    dir_buf.pushAscii("lib27", .{});
    _ = win32.CreateDirectoryW(dir_buf.z(), null);
    var fa: PathBuf = .{};
    _ = fa.set(dir_buf.z());
    fa.push(L("资料 A"));
    _ = win32.CreateDirectoryW(fa.z(), null);
    var fb: PathBuf = .{};
    _ = fb.set(dir_buf.z());
    fb.pushAscii("b&c", .{});
    _ = win32.CreateDirectoryW(fb.z(), null);
    const a8 = try std.unicode.utf16LeToUtf8Alloc(a, fa.z());
    const b8 = try std.unicode.utf16LeToUtf8Alloc(a, fb.z());
    const b8x = try std.mem.replaceOwned(u8, a, b8, "&", "&amp;");
    const xml = try std.fmt.allocPrint(a,
        \\<?xml version="1.0" encoding="UTF-8"?>
        \\<libraryDescription xmlns="http://schemas.microsoft.com/windows/2009/library">
        \\<name>zfe 测试库</name><version>1</version><isLibraryPinned>true</isLibraryPinned>
        \\<searchConnectorDescriptionList>
        \\<searchConnectorDescription><isDefaultSaveLocation>true</isDefaultSaveLocation><simpleLocation><url>knownfolder:{{FDD39AD0-238F-46AF-ADB4-6C85480369C7}}</url></simpleLocation></searchConnectorDescription>
        \\<searchConnectorDescription><simpleLocation><url>{s}</url></simpleLocation></searchConnectorDescription>
        \\<searchConnectorDescription><simpleLocation><url>{s}</url></simpleLocation></searchConnectorDescription>
        \\</searchConnectorDescriptionList>
        \\</libraryDescription>
    , .{ a8, b8x });
    var lf: PathBuf = .{};
    _ = lf.set(dir_buf.z());
    lf.pushAscii("test.library-ms", .{});
    {
        const h = win32.CreateFileW(lf.z(), win32.GENERIC_WRITE, 0, null, win32.CREATE_ALWAYS, 0, null);
        if (h == windows.INVALID_HANDLE_VALUE) {
            try out.print("写测试库文件失败\n", .{});
            try out.flush();
            return;
        }
        defer _ = windows.CloseHandle(h);
        var wrote: u32 = 0;
        _ = win32.WriteFile(h, xml.ptr, @intCast(xml.len), &wrote, null);
    }
    var data: [16 * 1024]u8 = undefined;
    const bytes = recent.readSmall(lf.z(), &data) orelse return;
    const ours = (try libraries.readOne(a, bytes, L("test.library-ms"))) orelse {
        try out.print("zfe 解析测试库失败\n", .{});
        try out.flush();
        return;
    };
    var sf: std.ArrayList([]u16) = .empty;
    const sok = libraries.shellFolders(a, lf.z(), &sf);
    try out.print("自己写的测试库：zfe 读到 {d} 个位置，Shell {s} {d} 个；{s}\n", .{
        ours.folders.len,
        if (sok) "读到" else "读取失败，",
        sf.items.len,
        if (sok and sameSet(ours.folders, sf.items)) "位置一致（含普通路径和 & 实体）" else "位置不一致",
    });
    for (ours.folders) |f| try out.print("  - zfe：{f}\n", .{std.unicode.fmtUtf16Le(f)});
    for (sf.items) |f| try out.print("  - Shell：{f}\n", .{std.unicode.fmtUtf16Le(f)});

    // 计时：读出全部库（导航窗格启动时要做的事）
    var best_ours: f64 = std.math.inf(f64);
    var best_shell: f64 = std.math.inf(f64);
    const rounds = 20;
    for (0..5) |_| {
        var t0 = qpc();
        for (0..rounds) |_| {
            var ls = try libraries.list(gpa, false);
            ls.deinit();
        }
        best_ours = @min(best_ours, msSince(t0));
        t0 = qpc();
        for (0..rounds) |_| {
            var ar: std.heap.ArenaAllocator = .init(gpa);
            defer ar.deinit();
            for (libs.items) |l| {
                const fz = try ar.allocator().dupeSentinel(u16, l.file, 0);
                std.mem.doNotOptimizeAway(libraries.shellLabel(ar.allocator(), fz));
                var tmp: std.ArrayList([]u16) = .empty;
                std.mem.doNotOptimizeAway(libraries.shellFolders(ar.allocator(), fz, &tmp));
            }
        }
        best_shell = @min(best_shell, msSince(t0));
    }
    try out.print("\n| 读出全部 {d} 个库（名字 + 位置） | 每次（{d} 次一轮，5 轮取最快） |\n|---|---:|\n", .{ libs.items.len, rounds });
    try out.print("| zfe：读 .library-ms 自己解析 | {d:.3} ms |\n", .{best_ours / rounds});
    try out.print("| IShellLibrary::GetFolders + IShellItem::GetDisplayName | {d:.3} ms |\n", .{best_shell / rounds});
    try out.flush();
}

/// 两组路径一样（不分大小写、不管顺序）。
fn sameSet(x: []const []u16, y: []const []u16) bool {
    if (x.len != y.len) return false;
    outer: for (x) |p| {
        for (y) |q| if (eqlNoCase(p, q)) continue :outer;
        return false;
    }
    return true;
}

// ---------------------------------------------------------------- 28. 网络里的计算机

/// “网络”：zfe 自己发 WS-Discovery Probe（platform/win/netdiscover.zig，等 2 秒收回复）；
/// 资源管理器那边是“网络”文件夹（CLSID_NetworkExplorerFolder）的 EnumObjects（Function Discovery）。
/// 两边找到的计算机比一比；Shell 第一次枚举可能只返回它已经缓存的结果，所以连着枚举两次。
fn benchNetwork() !void {
    try out.print("\n### 28. 网络里的计算机（WS-Discovery）\n\n", .{});
    try out.flush();
    const gpa = std.heap.page_allocator;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    const t0 = qpc();
    const r = netdiscover.discover(a, 2000) catch |e| {
        try out.print("zfe 发现失败：{t}\n", .{e});
        try out.flush();
        return;
    };
    const ours_ms = msSince(t0);
    try out.print("zfe：从 {d} 块网卡发 Probe，等回复 {d:.0} ms，反查名字 {d:.1} ms；找到 {d} 台计算机，另有 {d} 个别的设备", .{ r.interfaces, r.wait_ms, r.names_ms, r.computers.items.len, r.other_devices });
    for (r.computers.items, 0..) |c, i| try out.print("{s}{f}（{f}）", .{ if (i == 0) "：" else "、", std.unicode.fmtUtf16Le(c.name), std.unicode.fmtUtf16Le(c.ip) });
    try out.print("\n\n", .{});

    var shell_names: [2]std.ArrayList([]u16) = .{ .empty, .empty };
    var shell_ms: [2]f64 = .{ 0, 0 };
    for (0..2) |k| {
        const t1 = qpc();
        shellNetwork(a, &shell_names[k]) catch |e| {
            try out.print("Shell 枚举“网络”失败：{t}\n", .{e});
            try out.flush();
            return;
        };
        shell_ms[k] = msSince(t1);
    }
    for (0..2) |k| {
        try out.print("Shell 第 {d} 次枚举：{d:.1} ms，{d} 项", .{ k + 1, shell_ms[k], shell_names[k].items.len });
        for (shell_names[k].items, 0..) |n, i| try out.print("{s}{f}", .{ if (i == 0) "：" else "、", std.unicode.fmtUtf16Le(n) });
        try out.print("\n", .{});
    }
    // Shell 的“网络”里除了计算机还有媒体设备、路由器等；只看 zfe 找到的计算机在不在 Shell 的列表里
    var missing: usize = 0;
    outer: for (r.computers.items) |c| {
        for (shell_names[1].items) |n| if (eqlNoCase(n, c.name)) continue :outer;
        missing += 1;
    }
    try out.print("\n| 做法 | 耗时 | 计算机 |\n|---|---:|---:|\n", .{});
    try out.print("| zfe：WS-Discovery Probe + GetNameInfoW | {d:.0} ms | {d} |\n", .{ ours_ms, r.computers.items.len });
    try out.print("| Shell：网络文件夹 EnumObjects（第二次） | {d:.0} ms | {d} 项（含非计算机设备） |\n\n", .{ shell_ms[1], shell_names[1].items.len });
    try out.print("检查：zfe 找到的计算机里有 {d} 台不在 Shell 的列表里\n", .{missing});
    try out.flush();
}

fn shellNetwork(a: std.mem.Allocator, names: *std.ArrayList([]u16)) !void {
    const folder = try shell.IShellFolder.fromPath(L("::{F02C1A0D-BE21-4350-88B0-7367FC96EF3C}"));
    defer folder.release();
    const e = try folder.enumObjects(shell.SHCONTF_FOLDERS | shell.SHCONTF_NONFOLDERS);
    defer e.release();
    var buf: [16]?*shell.ITEMIDLIST = undefined;
    while (true) {
        const got = e.next(&buf);
        if (got == 0) break;
        for (buf[0..got]) |pidl| {
            defer win32.CoTaskMemFree(pidl);
            var sr: shell.STRRET = undefined;
            folder.getDisplayNameOf(pidl.?, shell.SHGDN_NORMAL, &sr) catch continue;
            var str: ?[*:0]u16 = null;
            if (shell.StrRetToStrW(&sr, pidl, &str) < 0) continue;
            defer win32.CoTaskMemFree(str);
            try names.append(a, try a.dupe(u16, std.mem.span(str.?)));
        }
    }
}

// ============================================================================ 29. 新建 tar / tar.gz

fn benchTarCreate(gpa: std.mem.Allocator, base: [:0]const u16) !void {
    try out.print("\n### 29. 新建 tar / tar.gz（“压缩为 TAR / TAR.GZ 文件”）\n\n", .{});
    // 源：第 15 节建的那个文件夹（文本类、压不动的随机数据、一个 40 MiB 的大文件）
    var src: PathBuf = .{};
    _ = src.set(base);
    src.push(L("zipsrc"));
    if (win32.GetFileAttributesW(src.z()) == win32.INVALID_FILE_ATTRIBUTES) {
        try out.print("（跳过：第 15 节的源文件夹不在了）\n", .{});
        return;
    }
    var src_count: TreeCount = .{};
    countTree(gpa, src.slice(), &src_count);
    var tops: std.ArrayList([]const u16) = .empty;
    defer {
        for (tops.items) |t| gpa.free(t);
        tops.deinit(gpa);
    }
    for (0..12) |d| {
        var dp: PathBuf = .{};
        _ = dp.set(src.slice());
        dp.pushAscii("dir{d}", .{d});
        try tops.append(gpa, try gpa.dupe(u16, dp.slice()));
    }
    for (0..40) |f| {
        var fp: PathBuf = .{};
        _ = fp.set(src.slice());
        fp.pushAscii("blob{d}.bin", .{f});
        try tops.append(gpa, try gpa.dupe(u16, fp.slice()));
    }
    {
        var fp: PathBuf = .{};
        _ = fp.set(src.slice());
        fp.push(L("big.log"));
        try tops.append(gpa, try gpa.dupe(u16, fp.slice()));
    }
    try out.print("源文件夹：{d} 个文件，共 {d:.1} MiB。解开核对一律用系统的 tar.exe（libarchive，换一个实现来读）。\n\n", .{ src_count.files, @as(f64, @floatFromInt(src_count.bytes)) / (1024 * 1024) });
    try out.print("| 做法 | 耗时 | 大小 | tar.exe 解开后文件 | 解开后字节 |\n|---|---:|---:|---:|---:|\n", .{});
    try out.flush();

    const cpus = @min(16, std.Thread.getCpuCount() catch 4);
    const Variant = struct { name: []const u8, format: tarcreate.Format, threads: usize, file: []const u16, check: []const u16 };
    const variants = [_]Variant{
        .{ .name = "**zfe tar.gz：分段并行压缩（每 1 MiB 一个 gzip 成员）**", .format = .tar_gz, .threads = cpus, .file = L("new-ours.tar.gz"), .check = L("new-tgz-x") },
        .{ .name = "zfe tar.gz：单线程", .format = .tar_gz, .threads = 1, .file = L("new-ours1.tar.gz"), .check = L("new-tgz1-x") },
        .{ .name = "**zfe tar：分段并行写**", .format = .tar, .threads = cpus, .file = L("new-ours.tar"), .check = L("new-tar-x") },
    };
    var ok_all = true;
    for (variants) |v| {
        var zp: PathBuf = .{};
        _ = zp.set(base);
        zp.push(v.file);
        var st: tarcreate.Stats = .{};
        const t0 = qpc();
        const res = tarcreate.create(gpa, tops.items, zp.z(), .{ .format = v.format, .threads = v.threads }, &st);
        const ms = msSince(t0);
        var tc: TreeCount = .{};
        if (res) |_| {
            var xp: PathBuf = .{};
            _ = xp.set(base);
            xp.push(v.check);
            _ = win32.CreateDirectoryW(xp.z(), null);
            var cmd: std.ArrayList(u16) = .empty;
            defer cmd.deinit(gpa);
            try cmd.appendSlice(gpa, if (v.format == .tar) L("tar.exe -xf \"") else L("tar.exe -xzf \""));
            try cmd.appendSlice(gpa, zp.slice());
            try cmd.appendSlice(gpa, L("\" -C \""));
            try cmd.appendSlice(gpa, xp.slice());
            try cmd.appendSlice(gpa, L("\""));
            const code = runCmd(cmd.items) catch 999;
            if (code != 0) try out.print("（tar.exe 解开 {s} 的退出码 {d}）\n", .{ v.name, code });
            countTree(gpa, xp.slice(), &tc);
        } else |e| try out.print("（{s} 失败：{t}）\n", .{ v.name, e });
        if (tc.files != src_count.files or tc.bytes != src_count.bytes) ok_all = false;
        try out.print("| {s}（{d} 线程） | {d:.0} ms | {d:.1} MiB | {d} | {d} |\n", .{ v.name, v.threads, ms, @as(f64, @floatFromInt(fileLen(zp.z()))) / (1024 * 1024), tc.files, tc.bytes });
        try out.flush();
    }
    // 系统的 tar.exe 自己打包（-C 到源文件夹，打包里面的全部）
    const Sys = struct { name: []const u8, flags: []const u16, file: []const u16 };
    const sys = [_]Sys{
        .{ .name = "Windows 自带 tar.exe -czf（bsdtar / libarchive）", .flags = L("tar.exe -czf \""), .file = L("new-bsdtar.tar.gz") },
        .{ .name = "Windows 自带 tar.exe -cf", .flags = L("tar.exe -cf \""), .file = L("new-bsdtar.tar") },
    };
    for (sys) |v| {
        var zp: PathBuf = .{};
        _ = zp.set(base);
        zp.push(v.file);
        var cmd: std.ArrayList(u16) = .empty;
        defer cmd.deinit(gpa);
        try cmd.appendSlice(gpa, v.flags);
        try cmd.appendSlice(gpa, zp.slice());
        try cmd.appendSlice(gpa, L("\" -C \""));
        try cmd.appendSlice(gpa, src.slice());
        try cmd.appendSlice(gpa, L("\" ."));
        const t0 = qpc();
        const code = runCmd(cmd.items) catch 999;
        const ms = msSince(t0);
        try out.print("| {s}{s} | {d:.0} ms | {d:.1} MiB | | |\n", .{ v.name, if (code != 0) "（报错）" else "", ms, @as(f64, @floatFromInt(fileLen(zp.z()))) / (1024 * 1024) });
        try out.flush();
    }
    try out.print("\n检查：源 {d} 个文件 {d} 字节；zfe 打的包 tar.exe 解开后{s}。\n", .{ src_count.files, src_count.bytes, if (ok_all) "文件数、字节数都一致" else "**不一致**" });
    try out.flush();
}

// ============================================================================ 30. 属性列：尺寸、时长

/// 一张真的 PNG（RGB 8 位，无隔行；IDAT 用 zlib 压缩）。
fn makePng(gpa: std.mem.Allocator, w: u32, h: u32, seed: u32) ![]u8 {
    const flate = std.compress.flate;
    var raw: std.ArrayList(u8) = .empty;
    defer raw.deinit(gpa);
    for (0..h) |y| {
        try raw.append(gpa, 0); // 过滤：无
        for (0..w) |x| try raw.appendSlice(gpa, &.{ @truncate(x *% 7 +% seed), @truncate(y *% 5), @truncate(x ^ y) });
    }
    var z: std.Io.Writer.Allocating = try .initCapacity(gpa, raw.items.len + 1024);
    defer z.deinit();
    const window = try gpa.alloc(u8, flate.max_window_len);
    defer gpa.free(window);
    var c = try flate.Compress.init(&z.writer, window, .zlib, .default);
    try c.writer.writeAll(raw.items);
    try c.finish();
    var png: std.ArrayList(u8) = .empty;
    try png.appendSlice(gpa, "\x89PNG\r\n\x1a\n");
    var ihdr: [13]u8 = undefined;
    std.mem.writeInt(u32, ihdr[0..4], w, .big);
    std.mem.writeInt(u32, ihdr[4..8], h, .big);
    @memcpy(ihdr[8..13], &[_]u8{ 8, 2, 0, 0, 0 });
    try pngChunk(gpa, &png, "IHDR", &ihdr);
    try pngChunk(gpa, &png, "IDAT", z.written());
    try pngChunk(gpa, &png, "IEND", "");
    return png.toOwnedSlice(gpa);
}

fn pngChunk(gpa: std.mem.Allocator, png: *std.ArrayList(u8), kind: *const [4]u8, data: []const u8) !void {
    var len: [4]u8 = undefined;
    std.mem.writeInt(u32, &len, @intCast(data.len), .big);
    try png.appendSlice(gpa, &len);
    try png.appendSlice(gpa, kind);
    try png.appendSlice(gpa, data);
    var crc = std.hash.Crc32.init();
    crc.update(kind);
    crc.update(data);
    var cb: [4]u8 = undefined;
    std.mem.writeInt(u32, &cb, crc.final(), .big);
    try png.appendSlice(gpa, &cb);
}

/// 24 位 BMP（自下而上）。
fn makeBmp(gpa: std.mem.Allocator, w: u32, h: u32) ![]u8 {
    const stride = (w * 3 + 3) & ~@as(u32, 3);
    const size = 54 + stride * h;
    const buf = try gpa.alloc(u8, size);
    @memset(buf, 0x80);
    @memset(buf[0..54], 0);
    buf[0] = 'B';
    buf[1] = 'M';
    std.mem.writeInt(u32, buf[2..6], size, .little);
    std.mem.writeInt(u32, buf[10..14], 54, .little);
    std.mem.writeInt(u32, buf[14..18], 40, .little);
    std.mem.writeInt(i32, buf[18..22], @intCast(w), .little);
    std.mem.writeInt(i32, buf[22..26], @intCast(h), .little);
    std.mem.writeInt(u16, buf[26..28], 1, .little);
    std.mem.writeInt(u16, buf[28..30], 24, .little);
    return buf;
}

/// PCM WAV：22050 Hz 16 位单声道，`ms` 毫秒的锯齿波。
fn makeWav(gpa: std.mem.Allocator, ms: u32) ![]u8 {
    const rate = 22050;
    const samples: u32 = rate * ms / 1000;
    const data_len = samples * 2;
    const buf = try gpa.alloc(u8, 44 + data_len);
    @memcpy(buf[0..4], "RIFF");
    std.mem.writeInt(u32, buf[4..8], 36 + data_len, .little);
    @memcpy(buf[8..16], "WAVEfmt ");
    std.mem.writeInt(u32, buf[16..20], 16, .little);
    std.mem.writeInt(u16, buf[20..22], 1, .little);
    std.mem.writeInt(u16, buf[22..24], 1, .little);
    std.mem.writeInt(u32, buf[24..28], rate, .little);
    std.mem.writeInt(u32, buf[28..32], rate * 2, .little);
    std.mem.writeInt(u16, buf[32..34], 2, .little);
    std.mem.writeInt(u16, buf[34..36], 16, .little);
    @memcpy(buf[36..40], "data");
    std.mem.writeInt(u32, buf[40..44], data_len, .little);
    for (0..samples) |i| std.mem.writeInt(i16, buf[44 + 2 * i ..][0..2], @truncate(@as(i32, @intCast(i % 200)) * 300 - 30000), .little);
    return buf;
}

const MediaRes = struct { w: u32 = 0, h: u32 = 0, ms: ?u64 = null, ok: bool = false };

/// 第 30 节：详细信息视图的“尺寸”“时长”列。自己读文件头（core/mediainfo.zig）vs 属性系统
/// （SHGetPropertyStoreFromParsingName + IPropertyStore::GetValue，资源管理器的详细信息视图走的就是它）。
fn benchMediaProps(gpa: std.mem.Allocator, base: [:0]const u16) !void {
    try out.print("\n### 30. 属性列：图片尺寸、音频时长\n\n", .{});
    var dir: PathBuf = .{};
    _ = dir.set(base);
    dir.pushAscii("media30", .{});
    _ = win32.CreateDirectoryW(dir.z(), null);
    const per = 200;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var paths: std.ArrayList([:0]const u16) = .empty;
    var names: std.ArrayList([]const u16) = .empty;
    for (0..per) |i| {
        const k: u32 = @intCast(i);
        inline for (.{ "png", "bmp", "wav" }) |ext| {
            var p: PathBuf = .{};
            _ = p.set(dir.z());
            p.pushAscii("m{d:0>3}." ++ ext, .{i});
            const bytes = if (comptime std.mem.eql(u8, ext, "png"))
                try makePng(gpa, 16 + k % 97, 9 + (k * 7) % 61, k)
            else if (comptime std.mem.eql(u8, ext, "bmp"))
                try makeBmp(gpa, 5 + k % 83, 3 + (k * 5) % 71)
            else
                try makeWav(gpa, 300 + (k % 40) * 250);
            defer gpa.free(bytes);
            writeFileBytes(p.z(), bytes);
            const z = try a.dupeSentinel(u16, p.z(), 0);
            try paths.append(a, z);
            try names.append(a, z[dir.slice().len + 1 ..]);
        }
    }

    const ours = try a.alloc(MediaRes, paths.items.len);
    const theirs = try a.alloc(MediaRes, paths.items.len);
    var t_ours: FirstBest = .{};
    var t_shell: FirstBest = .{};
    for (0..4) |_| {
        {
            const t0 = qpc();
            for (paths.items, names.items, ours) |p, n, *r| {
                var eb: [8]u8 = undefined;
                var pr: mediaprops.Props = .{};
                _ = mediaprops.readOwn(p.ptr, mediaprops.extOf(&eb, n), .{ .size = true, .duration = true }, &pr);
                r.* = .{ .ok = pr.size != null or pr.duration_ms != null, .ms = pr.duration_ms };
                if (pr.size) |sz| {
                    r.w = sz.w;
                    r.h = sz.h;
                }
            }
            t_ours.add(msSince(t0));
        }
        {
            const t0 = qpc();
            for (paths.items, theirs) |p, *r| {
                r.* = .{};
                const st = mediaprops.Store.open(p.ptr) orelse continue;
                defer st.close();
                if (st.dims()) |sz| {
                    r.w = sz.w;
                    r.h = sz.h;
                    r.ok = true;
                }
                r.ms = st.durationMs();
                if (r.ms != null) r.ok = true;
            }
            t_shell.add(msSince(t0));
        }
    }
    var same: usize = 0;
    var shown: usize = 0;
    var mismatch: std.ArrayList(u8) = .empty;
    for (ours, theirs, names.items) |o, t, n| {
        // 时长：属性系统是 100 ns 的整数，换成毫秒后可能差 1
        const ms_same = if (o.ms != null and t.ms != null) @max(o.ms.?, t.ms.?) - @min(o.ms.?, t.ms.?) <= 1 else o.ms == null and t.ms == null;
        if (o.w == t.w and o.h == t.h and ms_same) {
            same += 1;
        } else if (shown < 5) {
            shown += 1;
            try mismatch.print(a, "  - {f}：zfe {d}×{d} {?d} ms，Shell {d}×{d} {?d} ms\n", .{ std.unicode.fmtUtf16Le(n), o.w, o.h, o.ms, t.w, t.h, t.ms });
        }
    }
    try out.print("{d} 个文件（PNG、BMP、WAV 各 {d} 个，尺寸和时长各不相同）。\n\n", .{ paths.items.len, per });
    try out.print("| 读全部 {d} 个的尺寸 / 时长 | 第 1 次 | 之后最快（3 次） | 相对 zfe |\n|---|---:|---:|---:|\n", .{paths.items.len});
    try out.print("| **zfe：自己读文件头（CreateFileW + 一两次 ReadFile）** | {d:.1} ms | {d:.1} ms | 1.0× |\n", .{ t_ours.first, t_ours.best });
    try out.print("| 属性系统：SHGetPropertyStoreFromParsingName + GetValue | {d:.1} ms | {d:.1} ms | {d:.1}× |\n", .{ t_shell.first, t_shell.best, t_shell.best / @max(0.001, t_ours.best) });
    try out.print("\n检查：{d} / {d} 个两边一致{s}\n", .{ same, paths.items.len, if (same == paths.items.len) "。" else "；不一致的前几个：" });
    if (mismatch.items.len > 0) try out.print("{s}", .{mismatch.items});
    // 按“时长”分组用的档位：系统的属性描述（System.Media.Duration）里有没有定义
    {
        var ar: std.heap.ArenaAllocator = .init(gpa);
        defer ar.deinit();
        if (propgroups.ranges(ar.allocator(), &propgroups.PKEY_Media_Duration)) |rr| {
            try out.print("\n按时长分组的档位（问系统的属性描述，{d} 档）：", .{rr.len});
            for (rr, 0..) |r, i| try out.print("{s}{f}（≥ {d} s）", .{ if (i == 0) "" else "、", std.unicode.fmtUtf16Le(r.label), r.min / 10_000_000 });
            try out.print("。\n", .{});
        } else try out.print("\n系统没给时长定义分组档位：按时长分组时每个不同的时长一组。\n", .{});
    }
    try out.flush();
}

// ============================================================================ 31. 新建 7z

fn benchSevenCreate(gpa: std.mem.Allocator, base: [:0]const u16) !void {
    try out.print("\n### 31. 新建 7z（“压缩为 7z 文件”）\n\n", .{});
    var src: PathBuf = .{};
    _ = src.set(base);
    src.push(L("zipsrc"));
    if (win32.GetFileAttributesW(src.z()) == win32.INVALID_FILE_ATTRIBUTES) {
        try out.print("（跳过：第 15 节的源文件夹不在了）\n", .{});
        return;
    }
    const seven = L("C:\\Program Files\\7-Zip\\7z.exe");
    const have7z = win32.GetFileAttributesW(seven) != win32.INVALID_FILE_ATTRIBUTES;
    var src_count: TreeCount = .{};
    countTree(gpa, src.slice(), &src_count);
    const tops = [_][]const u16{src.slice()};
    try out.print("源文件夹（和第 29 节同一个）：{d} 个文件，共 {d:.1} MiB。zfe 压的包用 7-Zip（7z.exe t 校验每个文件的 CRC，再 7z.exe x 解开数文件和字节）核对。\n\n", .{ src_count.files, @as(f64, @floatFromInt(src_count.bytes)) / (1024 * 1024) });
    try out.print("| 做法 | 耗时 | 大小 | 7z t | 解开后文件 | 解开后字节 |\n|---|---:|---:|---|---:|---:|\n", .{});
    try out.flush();

    const cpus = @min(16, std.Thread.getCpuCount() catch 4);
    const Variant = struct { name: []const u8, threads: usize, file: []const u16, check: []const u16 };
    const variants = [_]Variant{
        .{ .name = "**zfe 7z：分块并行 LZMA2（每 8 MiB 一块）**", .threads = cpus, .file = L("new-ours.7z"), .check = L("new-7z-x") },
        .{ .name = "zfe 7z：单线程", .threads = 1, .file = L("new-ours1.7z"), .check = L("new-7z1-x") },
    };
    var ok_all = true;
    for (variants) |v| {
        var zp: PathBuf = .{};
        _ = zp.set(base);
        zp.push(v.file);
        var st: sevenzipcreate.Stats = .{};
        const t0 = qpc();
        const res = sevenzipcreate.create(gpa, &tops, zp.z(), .{ .threads = v.threads }, &st);
        const ms = msSince(t0);
        var tc: TreeCount = .{};
        var test_code: u32 = 999;
        if (res) |_| {
            if (have7z) {
                var cmd: std.ArrayList(u16) = .empty;
                defer cmd.deinit(gpa);
                try cmd.appendSlice(gpa, L("\"C:\\Program Files\\7-Zip\\7z.exe\" t -bso0 -bsp0 \""));
                try cmd.appendSlice(gpa, zp.slice());
                try cmd.appendSlice(gpa, L("\""));
                test_code = runCmd(cmd.items) catch 999;
                var xp: PathBuf = .{};
                _ = xp.set(base);
                xp.push(v.check);
                cmd.clearRetainingCapacity();
                try cmd.appendSlice(gpa, L("\"C:\\Program Files\\7-Zip\\7z.exe\" x -bso0 -bsp0 -y \"-o"));
                try cmd.appendSlice(gpa, xp.slice());
                try cmd.appendSlice(gpa, L("\" \""));
                try cmd.appendSlice(gpa, zp.slice());
                try cmd.appendSlice(gpa, L("\""));
                const code = runCmd(cmd.items) catch 999;
                if (code != 0) try out.print("（7z.exe 解开 {s} 的退出码 {d}）\n", .{ v.name, code });
                countTree(gpa, xp.slice(), &tc);
            }
        } else |e| try out.print("（{s} 失败：{t}）\n", .{ v.name, e });
        if (test_code != 0 or tc.files != src_count.files or tc.bytes != src_count.bytes) ok_all = false;
        try out.print("| {s}（{d} 线程） | {d:.0} ms | {d:.1} MiB | {s} | {d} | {d} |\n", .{ v.name, v.threads, ms, @as(f64, @floatFromInt(fileLen(zp.z()))) / (1024 * 1024), if (test_code == 0) "通过" else "**失败**", tc.files, tc.bytes });
        try out.flush();
    }
    if (have7z) {
        // 7-Zip 自己压同一个文件夹：最快（-mx1）和默认（-mx5），都是 LZMA2、多线程
        const Sys = struct { name: []const u8, flags: []const u16, file: []const u16 };
        const sys = [_]Sys{
            .{ .name = "7-Zip 7z.exe a -mx1（最快）", .flags = L(" -mx1"), .file = L("new-7zip1.7z") },
            .{ .name = "7-Zip 7z.exe a（默认 -mx5）", .flags = L(""), .file = L("new-7zip5.7z") },
        };
        for (sys) |v| {
            var zp: PathBuf = .{};
            _ = zp.set(base);
            zp.push(v.file);
            var cmd: std.ArrayList(u16) = .empty;
            defer cmd.deinit(gpa);
            try cmd.appendSlice(gpa, L("\"C:\\Program Files\\7-Zip\\7z.exe\" a -bso0 -bsp0"));
            try cmd.appendSlice(gpa, v.flags);
            try cmd.appendSlice(gpa, L(" \""));
            try cmd.appendSlice(gpa, zp.slice());
            try cmd.appendSlice(gpa, L("\" \""));
            try cmd.appendSlice(gpa, src.slice());
            try cmd.appendSlice(gpa, L("\""));
            const t0 = qpc();
            const code = runCmd(cmd.items) catch 999;
            const ms = msSince(t0);
            try out.print("| {s}{s} | {d:.0} ms | {d:.1} MiB | | | |\n", .{ v.name, if (code != 0) "（报错）" else "", ms, @as(f64, @floatFromInt(fileLen(zp.z()))) / (1024 * 1024) });
            try out.flush();
        }
    } else try out.print("（这台机器上没有 7-Zip，没法核对和对比）\n", .{});
    try out.print("\n检查：源 {d} 个文件 {d} 字节；zfe 压的 7z 用 7-Zip 校验、解开后{s}。\n", .{ src_count.files, src_count.bytes, if (ok_all) "文件数、字节数都一致" else "**不一致**" });
    try out.flush();
}
