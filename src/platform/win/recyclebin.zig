//! 回收站视图的数据：自己读各个盘的 `X:\$Recycle.Bin\<用户 SID>\`，不走 Shell 命名空间。
//!
//! 每个删除的项目在那里有一对文件（Vista 起的格式，后缀相同）：
//!   * `$Rxxxxxx.ext`：项目本身（文件或整个文件夹，原样搬过来）；
//!   * `$Ixxxxxx.ext`：记录原路径、大小、删除时间。布局（小端）：
//!       0x00 u64 版本（1 = Vista～8.1，2 = Windows 10 起）
//!       0x08 i64 原大小（字节；文件夹是整个文件夹的大小）
//!       0x10 i64 删除时间（FILETIME）
//!       v1：0x18 起 520 字节 UTF-16 原路径，不足补 0
//!       v2：0x18 u32 原路径的字符数（含结尾 0），0x1C 起 UTF-16 原路径
//!     参考 Autopsy ExtractRecycleBin.java（V1_FILE_NAME_OFFSET = 24、V2_FILE_NAME_OFFSET = 28、
//!     长度 ×2 按 UTF-16 读）和 gamingwithevets 的 $I 文件说明。
//!
//! 比 Shell 快在哪（基准第 13 节对比 IShellFolder2 枚举回收站 + GetDetailsOf 取“原位置 / 删除日期”）：
//!   目录用 NtQueryDirectoryFile 一次读一大块；`$I` 相对目录句柄打开、一次 ReadFile 读完；
//!   项目多时多线程读。还原就是把 `$R` 改名回原路径、删掉 `$I`——和 Shell 的“还原”做的是同一件事。

const std = @import("std");
const windows = std.os.windows;
const core = @import("core");
const i18n = core.i18n;
const win32 = @import("win32.zig");
const nt = @import("nt.zig");
const dirscan = @import("dirscan.zig");
const fastdelete = @import("fastdelete.zig");
const Identity = @import("fileidentity.zig").Identity;

const Allocator = std.mem.Allocator;

pub const Item = struct {
    /// 原来的完整路径
    original: []u16,
    /// 回收站里的 `$R…`（完整 Win32 路径，以 0 结尾）
    r_path: [:0]u16,
    size: u64,
    /// 删除时间（FILETIME 刻度）
    deleted: i64,
    attrs: windows.FILE.ATTRIBUTE,
    identity: ?Identity = null,

    /// `$R…` 所在的回收站文件夹（Win32 路径）
    pub fn binDir(it: Item) []const u16 {
        return it.r_path[0 .. std.mem.lastIndexOfScalar(u16, it.r_path, '\\') orelse 0];
    }
    /// `$R…` 的名字
    pub fn rName(it: Item) []const u16 {
        const s = std.mem.lastIndexOfScalar(u16, it.r_path, '\\') orelse return it.r_path;
        return it.r_path[s + 1 ..];
    }
};

/// 条目里的字符串由 `item_alloc` 分配（读 `$I` 的线程也要分配，必须线程安全）。
pub const item_alloc = std.heap.smp_allocator;

pub fn freeItem(it: Item) void {
    item_alloc.free(it.original);
    item_alloc.free(it.r_path);
}

pub fn freeItems(gpa: Allocator, items: *std.ArrayList(Item)) void {
    for (items.items) |it| freeItem(it);
    items.deinit(gpa);
}

// ---------------------------------------------------------------- 当前用户的 SID

extern "advapi32" fn OpenProcessToken(windows.HANDLE, u32, *windows.HANDLE) callconv(.winapi) win32.BOOL;
extern "advapi32" fn GetTokenInformation(windows.HANDLE, u32, ?*anyopaque, u32, *u32) callconv(.winapi) win32.BOOL;
extern "advapi32" fn ConvertSidToStringSidW(*anyopaque, *?[*:0]u16) callconv(.winapi) win32.BOOL;
extern "kernel32" fn LocalFree(?*anyopaque) callconv(.winapi) ?*anyopaque;
const TOKEN_QUERY = 0x0008; // winnt.h
const TokenUser = 1; // TOKEN_INFORMATION_CLASS

/// "S-1-5-21-…"，写进 `buf`。
pub fn userSid(buf: []u16) ?[]u16 {
    var tok: windows.HANDLE = undefined;
    if (!OpenProcessToken(win32.GetCurrentProcess(), TOKEN_QUERY, &tok).toBool()) return null;
    defer windows.CloseHandle(tok);
    // TOKEN_USER { SID_AND_ATTRIBUTES { PSID Sid; DWORD Attributes; } } 后面跟着 SID 本身
    var info: [256]u8 align(8) = undefined;
    var len: u32 = 0;
    if (!GetTokenInformation(tok, TokenUser, &info, info.len, &len).toBool()) return null;
    const sid: *anyopaque = @as(*const *anyopaque, @ptrCast(&info)).*;
    var str: ?[*:0]u16 = null;
    if (!ConvertSidToStringSidW(sid, &str).toBool()) return null;
    defer _ = LocalFree(str);
    const s = std.mem.sliceTo(str.?, 0);
    if (s.len > buf.len) return null;
    @memcpy(buf[0..s.len], s);
    return buf[0..s.len];
}

// ---------------------------------------------------------------- 读取

/// 有回收站的盘：本地固定盘和可移动盘（U 盘也有自己的 $Recycle.Bin）。
fn binDrives() u32 {
    var mask = win32.GetLogicalDrives();
    var out: u32 = 0;
    var i: u5 = 0;
    while (mask != 0) : ({
        mask >>= 1;
        i += 1;
    }) {
        if (mask & 1 == 0) continue;
        const root = [4:0]u16{ 'A' + @as(u16, i), ':', '\\', 0 };
        const t = win32.GetDriveTypeW(&root);
        if (t == win32.DRIVE_FIXED or t == win32.DRIVE_REMOVABLE) out |= @as(u32, 1) << i;
    }
    return out;
}

const Pending = struct {
    bin: []const u16, // Win32 路径 X:\$Recycle.Bin\SID（指向 bins 里的字符串）
    dir: windows.HANDLE,
    i_name: []u16,
    r_name: []u16,
    attrs: windows.FILE.ATTRIBUTE,
    out: ?Item = null,
};

/// 读出所有盘上当前用户回收站里的项目，追加到 `out`。
pub fn list(gpa: Allocator, out: *std.ArrayList(Item)) !void {
    var sid_buf: [192]u16 = undefined;
    const sid = userSid(&sid_buf) orelse return error.NoSid;

    var bins: std.ArrayList([]u16) = .empty;
    defer {
        for (bins.items) |b| gpa.free(b);
        bins.deinit(gpa);
    }
    var dirs: std.ArrayList(windows.HANDLE) = .empty;
    defer {
        for (dirs.items) |h| nt.close(h);
        dirs.deinit(gpa);
    }
    var pending: std.ArrayList(Pending) = .empty;
    defer {
        for (pending.items) |p| {
            gpa.free(p.i_name);
            gpa.free(p.r_name);
            if (p.out) |it| freeItem(it);
        }
        pending.deinit(gpa);
    }

    const raw = try gpa.alignedAlloc(u8, .@"8", dirscan.buffer_size);
    defer gpa.free(raw);
    const buf: *align(8) [dirscan.buffer_size]u8 = raw[0..dirscan.buffer_size];
    const never: std.atomic.Value(u32) = .init(0);

    const mask = binDrives();
    var d: u5 = 0;
    while (true) : (d += 1) {
        if (mask & (@as(u32, 1) << d) != 0) {
            try scanDrive(gpa, 'A' + @as(u16, d), sid, buf, &never, &bins, &dirs, &pending);
        }
        if (d == 25) break;
    }

    readAll(pending.items);
    try out.ensureUnusedCapacity(gpa, pending.items.len);
    for (pending.items) |*p| if (p.out) |it| {
        out.appendAssumeCapacity(it);
        p.out = null;
    };
}

fn scanDrive(
    gpa: Allocator,
    letter: u16,
    sid: []const u16,
    buf: *align(8) [dirscan.buffer_size]u8,
    never: *const std.atomic.Value(u32),
    bins: *std.ArrayList([]u16),
    dirs: *std.ArrayList(windows.HANDLE),
    pending: *std.ArrayList(Pending),
) !void {
    const mid = std.unicode.utf8ToUtf16LeStringLiteral(":\\$Recycle.Bin\\");
    const bin = try gpa.alloc(u16, 1 + mid.len + sid.len);
    bin[0] = letter;
    @memcpy(bin[1..][0..mid.len], mid);
    @memcpy(bin[1 + mid.len ..], sid);
    bins.append(gpa, bin) catch |e| {
        gpa.free(bin);
        return e;
    };

    var nt_buf: [600]u16 = undefined;
    const nt_path = core.path.toNt(&nt_buf, bin) catch return;
    const dir = switch (nt.open(null, nt_path, .{ .SPECIFIC = .{ .FILE_DIRECTORY = .{ .LIST = true, .TRAVERSE = true } } }, .OPEN, .{ .dir = true }, .{})) {
        .ok => |h| h,
        .err => return, // 这个盘还没有回收站文件夹（从没删过东西）
    };
    dirs.append(gpa, dir) catch |e| {
        nt.close(dir);
        return e;
    };

    var entries: core.entries.List = .{};
    defer entries.deinit(gpa);
    dirscan.scan(gpa, nt_path, &entries, buf, .{ .current = never, .mine = 0 }) catch return;

    // 先把 $R 按后缀记下来（属性），再给每个 $I 配对
    var r_attrs: std.StringHashMapUnmanaged(windows.FILE.ATTRIBUTE) = .empty;
    defer r_attrs.deinit(gpa);
    const attrs = entries.items.items(.attrs);
    for (0..entries.len()) |i| {
        const n = entries.name(@intCast(i));
        if (n.len > 2 and n[0] == '$' and n[1] == 'R') try r_attrs.put(gpa, std.mem.sliceAsBytes(n[2..]), attrs[i]);
    }
    for (0..entries.len()) |i| {
        const n = entries.name(@intCast(i));
        if (n.len <= 2 or n[0] != '$' or n[1] != 'I') continue;
        const a = r_attrs.get(std.mem.sliceAsBytes(n[2..])) orelse continue; // 没有对应的 $R：Shell 也不显示
        const i_name = try gpa.dupe(u16, n);
        errdefer gpa.free(i_name);
        const r_name = try gpa.dupe(u16, n);
        errdefer gpa.free(r_name);
        r_name[1] = 'R';
        try pending.append(gpa, .{ .bin = bin, .dir = dir, .i_name = i_name, .r_name = r_name, .attrs = a });
    }
}

/// 多线程读 `$I`：少的时候在调用线程上读。
fn readAll(items: []Pending) void {
    const per_thread = 256;
    const n_threads = @min(8, (items.len + per_thread - 1) / per_thread);
    if (n_threads <= 1) return readRange(items);
    var threads: [8]?std.Thread = @splat(null);
    const chunk = (items.len + n_threads - 1) / n_threads;
    for (1..n_threads) |t| {
        const lo = @min(items.len, t * chunk);
        const hi = @min(items.len, lo + chunk);
        threads[t] = std.Thread.spawn(.{ .stack_size = 256 * 1024 }, readRange, .{items[lo..hi]}) catch null;
        if (threads[t] == null) readRange(items[lo..hi]);
    }
    readRange(items[0..@min(items.len, chunk)]);
    for (threads) |t| if (t) |th| th.join();
}

fn readRange(items: []Pending) void {
    // v2 的路径最长 32767 个字符
    var data: [28 + 32768 * 2]u8 align(8) = undefined;
    for (items) |*p| p.out = readOne(p, &data) catch null;
}

fn readOne(p: *Pending, data: []align(8) u8) !?Item {
    const h = switch (nt.open(p.dir, p.i_name, .{ .GENERIC = .{ .READ = true } }, .OPEN, .{ .non_dir = true }, .{})) {
        .ok => |h| h,
        .err => return null,
    };
    defer nt.close(h);
    var got: u32 = 0;
    if (!win32.ReadFile(h, data.ptr, @intCast(data.len), &got, null).toBool()) return null;
    const bytes = data[0..got];
    if (bytes.len < 24) return null;
    const version = std.mem.readInt(u64, bytes[0..8], .little);
    const size = std.mem.readInt(u64, bytes[8..16], .little);
    const deleted = std.mem.readInt(i64, bytes[16..24], .little);
    var name: []align(1) const u16 = undefined;
    if (version == 1) {
        const raw = bytes[24..@min(bytes.len, 24 + 520)];
        name = std.mem.bytesAsSlice(u16, raw[0 .. raw.len & ~@as(usize, 1)]);
    } else {
        if (bytes.len < 28) return null;
        const chars = std.mem.readInt(u32, bytes[24..28], .little);
        const end = @min(bytes.len, 28 + @as(usize, chars) * 2);
        name = std.mem.bytesAsSlice(u16, bytes[28 .. 28 + ((end - 28) & ~@as(usize, 1))]);
    }
    // 截到第一个 0
    var len: usize = 0;
    while (len < name.len and name[len] != 0) len += 1;
    if (len == 0) return null;

    const original = try item_alloc.alloc(u16, len);
    errdefer item_alloc.free(original);
    for (original, name[0..len]) |*o, c| o.* = c;
    const r_path = try item_alloc.allocSentinel(u16, p.bin.len + 1 + p.r_name.len, 0);
    @memcpy(r_path[0..p.bin.len], p.bin);
    r_path[p.bin.len] = '\\';
    @memcpy(r_path[p.bin.len + 1 ..], p.r_name);
    return .{ .original = original, .r_path = r_path, .size = size, .deleted = deleted, .attrs = p.attrs };
}

// ---------------------------------------------------------------- 还原 / 永久删除

extern "shell32" fn SHChangeNotify(i32, u32, ?*const anyopaque, ?*const anyopaque) callconv(.winapi) void;
// shlobj.h
const SHCNE_CREATE = 0x00000002;
const SHCNE_DELETE = 0x00000004;
const SHCNE_MKDIR = 0x00000008;
const SHCNE_RMDIR = 0x00000010;
const SHCNF_PATHW = 0x0005;

fn notify(event: i32, path: [*:0]const u16) void {
    SHChangeNotify(event, SHCNF_PATHW, path, null);
}

/// `$R…` 对应的 `$I…`（同一个文件夹、同一个后缀）。
fn infoPath(buf: []u16, r_path: []const u16) ?[:0]u16 {
    if (r_path.len + 1 > buf.len) return null;
    const s = std.mem.lastIndexOfScalar(u16, r_path, '\\') orelse return null;
    @memcpy(buf[0..r_path.len], r_path);
    buf[s + 2] = 'I';
    buf[r_path.len] = 0;
    return buf[0..r_path.len :0];
}

/// 一层层建好 `dir`（已存在的跳过）。
fn ensureDir(dir: []const u16) void {
    var buf: [core.path.max_len + 1]u16 = undefined;
    if (dir.len >= buf.len) return;
    @memcpy(buf[0..dir.len], dir);
    buf[dir.len] = 0;
    if (win32.GetFileAttributesW(buf[0..dir.len :0]) != win32.INVALID_FILE_ATTRIBUTES) return;
    if (core.path.parent(dir)) |up| ensureDir(up);
    if (win32.CreateDirectoryW(buf[0..dir.len :0], null).toBool()) notify(SHCNE_MKDIR, buf[0..dir.len :0]);
}

pub const RestoreResult = struct { restored: usize = 0, conflicts: usize = 0, failed: usize = 0 };

/// 把条目搬回原处（原文件夹没了就重建），删掉配对的 `$I`。原处已经有同名的东西就不动（计入 conflicts）。
pub fn restore(items: []const Item) RestoreResult {
    var r: RestoreResult = .{};
    var obuf: [core.path.max_len + 1]u16 = undefined;
    var ibuf: [core.path.max_len + 1]u16 = undefined;
    for (items) |it| {
        if (it.original.len >= obuf.len) {
            r.failed += 1;
            continue;
        }
        @memcpy(obuf[0..it.original.len], it.original);
        obuf[it.original.len] = 0;
        const orig = obuf[0..it.original.len :0];
        if (win32.GetFileAttributesW(orig) != win32.INVALID_FILE_ATTRIBUTES) {
            r.conflicts += 1;
            continue;
        }
        if (core.path.parent(it.original)) |up| ensureDir(up);
        // 同一个卷（每个盘有自己的回收站），只是改名，不复制
        if (!win32.MoveFileExW(it.r_path, orig, 0).toBool()) {
            r.failed += 1;
            continue;
        }
        if (infoPath(&ibuf, it.r_path)) |ip| _ = win32.DeleteFileW(ip);
        const dir = it.attrs.DIRECTORY;
        notify(if (dir) SHCNE_RMDIR else SHCNE_DELETE, it.r_path);
        notify(if (dir) SHCNE_MKDIR else SHCNE_CREATE, orig);
        r.restored += 1;
    }
    return r;
}

/// 永久删除条目（`$R` 连同里面的一切，以及 `$I`）。按回收站文件夹分组，每组交给 fastdelete 并行删。
pub fn destroy(gpa: Allocator, items: []const Item, stats: *fastdelete.Stats) !void {
    var done = try std.DynamicBitSetUnmanaged.initEmpty(gpa, items.len);
    defer done.deinit(gpa);
    var names: std.ArrayList([]const u16) = .empty;
    defer {
        for (names.items) |n| gpa.free(n);
        names.deinit(gpa);
    }
    var nt_buf: [600]u16 = undefined;
    for (items, 0..) |first, i| {
        if (done.isSet(i)) continue;
        const bin = first.binDir();
        for (names.items) |n| gpa.free(n);
        names.clearRetainingCapacity();
        for (items[i..], i..) |it, j| {
            if (done.isSet(j) or !std.mem.eql(u16, it.binDir(), bin)) continue;
            done.set(j);
            const r = try gpa.dupe(u16, it.rName());
            names.append(gpa, r) catch |e| {
                gpa.free(r);
                return e;
            };
            const inf = try gpa.dupe(u16, it.rName());
            inf[1] = 'I';
            names.append(gpa, inf) catch |e| {
                gpa.free(inf);
                return e;
            };
        }
        const container = core.path.toNt(&nt_buf, bin) catch continue;
        fastdelete.deleteItems(gpa, container, names.items, .{}, stats) catch |e| switch (e) {
            error.OutOfMemory => return e,
            error.OpenContainerFailed => {
                _ = stats.failed.fetchAdd(names.items.len / 2, .monotonic);
                continue;
            },
        };
    }
    for (items) |it| notify(if (it.attrs.DIRECTORY) SHCNE_RMDIR else SHCNE_DELETE, it.r_path);
}

// ---------------------------------------------------------------- 删到回收站（自己做）
//
// Shell（IFileOperation + FOFX_RECYCLEONDELETE）删到回收站时，在文件系统上做的就是两步：
// 在 `X:\$Recycle.Bin\<SID>\` 写一个 `$I…` 记录，再把项目改名成同一个后缀的 `$R…`（同一个卷，不复制）。
// 自己做省掉了 Shell 文件操作引擎的逐项开销（基准第 13 节）。下面这些情况一律交回给 Shell，由它按自己的规则处理
// （提示“太大，无法放入回收站”、按设置直接永久删除、第一次在这个盘上建回收站文件夹……）：
//   * 不是本地固定盘上的 NTFS；这个盘上还没有当前用户的回收站文件夹；
//   * 这个卷在注册表里没有 MaxCapacity，或者设置了“不将文件移到回收站”（NukeOnDelete）；
//   * 组策略设置了 NoRecycleFiles 或 RecycleBinSize；
//   * 放进去以后会超过回收站的最大容量；
//   * 改名失败（文件被占用等）——Shell 会弹它自己的“文件正在使用”对话框。

extern "kernel32" fn GetVolumeNameForVolumeMountPointW([*:0]const u16, [*]u16, u32) callconv(.winapi) win32.BOOL;
extern "kernel32" fn GetSystemTimeAsFileTime(*windows.FILETIME) callconv(.winapi) void;
extern "shell32" fn SHUpdateRecycleBinIcon() callconv(.winapi) void;
const HKEY_LOCAL_MACHINE: win32.HKEY = @ptrFromInt(0x80000002);

fn readDword(root: win32.HKEY, subkey: [*:0]const u16, value: [*:0]const u16) ?u32 {
    var data: u32 = 0;
    var cb: u32 = @sizeOf(u32);
    if (win32.RegGetValueW(root, subkey, value, win32.RRF_RT_REG_DWORD, null, &data, &cb) != 0) return null;
    return data;
}

pub const Eligibility = union(enum) {
    /// 回收站在这个卷上最多能放多少字节
    ok: u64,
    /// 为什么交给 Shell
    no: []const u8,
};

/// 这个盘能不能自己删到回收站。
pub fn eligibility(letter: u16) Eligibility {
    const root = [4:0]u16{ letter, ':', '\\', 0 };
    if (win32.GetDriveTypeW(&root) != win32.DRIVE_FIXED) return .{ .no = i18n.t("不是本地固定盘") };
    var fs: [16]u16 = undefined;
    if (!win32.GetVolumeInformationW(&root, null, 0, null, null, null, &fs, fs.len).toBool()) return .{ .no = i18n.t("读不到卷信息") };
    if (!std.mem.eql(u16, std.mem.sliceTo(&fs, 0), std.unicode.utf8ToUtf16LeStringLiteral("NTFS"))) return .{ .no = i18n.t("不是 NTFS") };
    const pol = std.unicode.utf8ToUtf16LeStringLiteral("Software\\Microsoft\\Windows\\CurrentVersion\\Policies\\Explorer");
    for ([_]win32.HKEY{ win32.HKEY_CURRENT_USER, HKEY_LOCAL_MACHINE }) |hk| {
        if (readDword(hk, pol, std.unicode.utf8ToUtf16LeStringLiteral("NoRecycleFiles"))) |v| if (v != 0) return .{ .no = i18n.t("组策略：不使用回收站") };
        if (readDword(hk, pol, std.unicode.utf8ToUtf16LeStringLiteral("RecycleBinSize")) != null) return .{ .no = i18n.t("组策略限制了回收站大小") };
    }
    // \\?\Volume{GUID}\ → {GUID}
    var vol: [64]u16 = undefined;
    if (!GetVolumeNameForVolumeMountPointW(&root, &vol, vol.len).toBool()) return .{ .no = i18n.t("取不到卷 GUID") };
    const v = std.mem.sliceTo(&vol, 0);
    const open = std.mem.indexOfScalar(u16, v, '{') orelse return .{ .no = i18n.t("取不到卷 GUID") };
    const close = std.mem.indexOfScalarPos(u16, v, open, '}') orelse return .{ .no = i18n.t("取不到卷 GUID") };
    const prefix = std.unicode.utf8ToUtf16LeStringLiteral("Software\\Microsoft\\Windows\\CurrentVersion\\Explorer\\BitBucket\\Volume\\");
    var key: [prefix.len + 40:0]u16 = undefined;
    const guid = v[open .. close + 1];
    @memcpy(key[0..prefix.len], prefix);
    @memcpy(key[prefix.len..][0..guid.len], guid);
    key[prefix.len + guid.len] = 0;
    const k = key[0 .. prefix.len + guid.len :0];
    if (readDword(win32.HKEY_CURRENT_USER, k, std.unicode.utf8ToUtf16LeStringLiteral("NukeOnDelete"))) |n| if (n != 0) return .{ .no = i18n.t("设置了删除时不放入回收站") };
    const mb = readDword(win32.HKEY_CURRENT_USER, k, std.unicode.utf8ToUtf16LeStringLiteral("MaxCapacity")) orelse return .{ .no = i18n.t("注册表里没有这个卷的回收站容量") };
    return .{ .ok = @as(u64, mb) << 20 };
}

/// 文件或整个文件夹的逻辑大小（不跟随链接 / 联接）。
fn treeSize(gpa: Allocator, nt_path: []const u16, buf: *align(8) [dirscan.buffer_size]u8) u64 {
    var ents: core.entries.List = .{};
    defer ents.deinit(gpa);
    const never: std.atomic.Value(u32) = .init(0);
    dirscan.scan(gpa, nt_path, &ents, buf, .{ .current = &never, .mine = 0 }) catch return 0;
    var total: u64 = 0;
    const s = ents.items.slice();
    var child: std.ArrayList(u16) = .empty;
    defer child.deinit(gpa);
    for (0..ents.len()) |i| {
        const a = s.items(.attrs)[i];
        const n = ents.name(@intCast(i));
        if (a.DIRECTORY) {
            if (a.REPARSE_POINT) continue;
            if (std.mem.eql(u16, n, &.{'.'}) or std.mem.eql(u16, n, &.{ '.', '.' })) continue;
            child.clearRetainingCapacity();
            child.appendSlice(gpa, nt_path) catch return total;
            child.append(gpa, '\\') catch return total;
            child.appendSlice(gpa, n) catch return total;
            total += treeSize(gpa, child.items, buf);
        } else total += s.items(.size)[i];
    }
    return total;
}

const Vol = struct {
    state: enum { unknown, ok, no } = .unknown,
    reason: []const u8 = "",
    dir: ?windows.HANDLE = null,
    bin: []u16 = &.{},
    free: u64 = 0,
};

pub const MoveResult = struct {
    moved: usize = 0,
    /// 交给 Shell 的第一个原因（给状态栏 / 基准看）
    reason: []const u8 = "",
};

/// 把 `paths`（完整 Win32 路径）删到回收站。成功的条目追加到 `out`（撤销时用 `restore`），
/// 没法自己做的路径下标追加到 `fallback`，由调用方交给 Shell。
pub fn moveToBin(gpa: Allocator, paths: []const [:0]const u16, out: *std.ArrayList(Item), fallback: *std.ArrayList(usize)) !MoveResult {
    return moveToBinImpl(gpa, paths, out, fallback, null);
}

const Checked = struct { expected: []const Identity, completed: []bool };

/// 重做删除：核对用于改名的同一个句柄，避免检查后再按路径打开另一个文件。
pub fn moveToBinChecked(gpa: Allocator, paths: []const [:0]const u16, expected: []const Identity, completed: []bool, out: *std.ArrayList(Item), fallback: *std.ArrayList(usize)) !MoveResult {
    std.debug.assert(paths.len == expected.len and paths.len == completed.len);
    @memset(completed, false);
    return moveToBinImpl(gpa, paths, out, fallback, .{ .expected = expected, .completed = completed });
}

fn moveToBinImpl(gpa: Allocator, paths: []const [:0]const u16, out: *std.ArrayList(Item), fallback: *std.ArrayList(usize), checked: ?Checked) !MoveResult {
    try out.ensureUnusedCapacity(gpa, paths.len);
    try fallback.ensureUnusedCapacity(gpa, paths.len);
    var res: MoveResult = .{};
    var vols: [26]Vol = @splat(.{});
    defer for (&vols) |*v| {
        if (v.dir) |h| nt.close(h);
        gpa.free(v.bin);
    };
    var sid_buf: [192]u16 = undefined;
    const sid = userSid(&sid_buf);
    const raw = try gpa.alignedAlloc(u8, .@"8", dirscan.buffer_size);
    defer gpa.free(raw);
    const buf: *align(8) [dirscan.buffer_size]u8 = raw[0..dirscan.buffer_size];
    var prng = std.Random.DefaultPrng.init(@bitCast(qpcNow() ^ @as(i64, win32.GetCurrentProcessId())));
    const rnd = prng.random();
    var now: windows.FILETIME = undefined;
    GetSystemTimeAsFileTime(&now);
    const deleted: i64 = @bitCast(@as(u64, now.dwHighDateTime) << 32 | now.dwLowDateTime);
    var existing: ?std.ArrayList(Item) = null;
    defer if (existing) |*e| freeItems(gpa, e);

    for (paths, 0..) |p, pi| {
        const giveUp = struct {
            fn f(r: *MoveResult, fb: *std.ArrayList(usize), g: Allocator, i: usize, why: []const u8) !void {
                if (r.reason.len == 0) r.reason = why;
                try fb.append(g, i);
            }
        }.f;
        if (p.len < 4 or p[1] != ':' or p[2] != '\\' or sid == null) {
            try giveUp(&res, fallback, gpa, pi, i18n.t("不是本地盘上的路径"));
            continue;
        }
        const up = if (p[0] >= 'a' and p[0] <= 'z') p[0] - 32 else p[0];
        if (up < 'A' or up > 'Z') {
            try giveUp(&res, fallback, gpa, pi, i18n.t("不是本地盘上的路径"));
            continue;
        }
        const v = &vols[up - 'A'];
        if (v.state == .unknown) {
            v.state = .no;
            switch (eligibility(up)) {
                .no => |why| v.reason = why,
                .ok => |max| ok: {
                    const mid = std.unicode.utf8ToUtf16LeStringLiteral(":\\$Recycle.Bin\\");
                    v.bin = try gpa.alloc(u16, 1 + mid.len + sid.?.len);
                    v.bin[0] = up;
                    @memcpy(v.bin[1..][0..mid.len], mid);
                    @memcpy(v.bin[1 + mid.len ..], sid.?);
                    var nb: [600]u16 = undefined;
                    const ntp = core.path.toNt(&nb, v.bin) catch {
                        v.reason = i18n.t("回收站路径太长");
                        break :ok;
                    };
                    v.dir = switch (nt.open(null, ntp, .{ .SPECIFIC = .{ .FILE_DIRECTORY = .{ .LIST = true, .TRAVERSE = true, .ADD_FILE = true, .ADD_SUBDIRECTORY = true } } }, .OPEN, .{ .dir = true }, .{})) {
                        .ok => |h| h,
                        .err => {
                            v.reason = i18n.t("这个盘上还没有回收站文件夹");
                            break :ok;
                        },
                    };
                    // 已经用掉的：这个盘上回收站里现有条目的大小之和
                    if (existing == null) {
                        existing = .empty;
                        list(gpa, &existing.?) catch {};
                    }
                    var used: u64 = 0;
                    for (existing.?.items) |it| {
                        if (it.r_path[0] == up) used += it.size;
                    }
                    v.free = max -| used;
                    v.state = .ok;
                },
            }
        }
        if (v.state != .ok) {
            try giveUp(&res, fallback, gpa, pi, v.reason);
            continue;
        }

        var nb: [core.path.max_len + 8]u16 = undefined;
        const ntp = core.path.toNt(&nb, p) catch {
            try giveUp(&res, fallback, gpa, pi, i18n.t("路径太长"));
            continue;
        };
        const h = switch (nt.open(null, ntp, .{ .STANDARD = .{ .RIGHTS = .{ .DELETE = true } }, .SPECIFIC = .{ .FILE = .{ .READ_ATTRIBUTES = true } } }, .OPEN, .{ .no_follow = true }, .{})) {
            .ok => |h| h,
            .err => {
                try giveUp(&res, fallback, gpa, pi, i18n.t("打不开（可能被占用或没有权限）"));
                continue;
            },
        };
        defer nt.close(h);
        const tag = nt.attributeTag(h) orelse {
            try giveUp(&res, fallback, gpa, pi, i18n.t("读不到属性"));
            continue;
        };
        const identity = Identity.fromHandle(h);
        if (checked) |c| {
            const want = c.expected[pi];
            if (identity == null or identity.?.volume != want.volume or !std.mem.eql(u8, &identity.?.file, &want.file)) {
                try giveUp(&res, fallback, gpa, pi, i18n.t("文件身份已改变或无法核对"));
                continue;
            }
        }
        const attrs: windows.FILE.ATTRIBUTE = @bitCast(tag.FileAttributes);
        const size: u64 = if (attrs.DIRECTORY and !attrs.REPARSE_POINT) treeSize(gpa, ntp, buf) else fileSize(h);
        if (size > v.free) {
            try giveUp(&res, fallback, gpa, pi, i18n.t("超过回收站的最大容量"));
            continue;
        }

        // $I 里记长文件名路径（和 Shell 一样）：`C:\Users\RUNNER~1\…` 这类 8.3 短名在还原列表里没法认，
        // 也会和 Shell 记下的条目对不上。路径里有 `~` 才可能是短名，才去查。
        var long_buf: [core.path.max_len + 1]u16 = undefined;
        const orig: []const u16 = if (std.mem.indexOfScalar(u16, p, '~') != null) blk: {
            const ln = win32.GetLongPathNameW(p, &long_buf, long_buf.len);
            break :blk if (ln > 0 and ln < long_buf.len) long_buf[0..ln] else p;
        } else p;

        // 后缀：6 个随机字母数字 + 原来的扩展名（和 Shell 的命名一样）
        const base = p[(std.mem.lastIndexOfScalar(u16, p, '\\') orelse 0) + 1 ..];
        const ext = if (std.mem.lastIndexOfScalar(u16, base, '.')) |d| (if (d > 0) base[d..] else base[0..0]) else base[0..0];
        if (ext.len > 200) {
            try giveUp(&res, fallback, gpa, pi, i18n.t("扩展名太长"));
            continue;
        }
        var name: [8 + 200]u16 = undefined;
        name[0] = '$';
        @memcpy(name[8..][0..ext.len], ext);
        const nm = name[0 .. 8 + ext.len];
        // 提前分配记录，确保改名成功后不因内存分配失败而丢掉撤销记录。
        const original = try item_alloc.dupe(u16, orig);
        errdefer item_alloc.free(original);
        const r_path = try item_alloc.allocSentinel(u16, v.bin.len + 1 + nm.len, 0);
        errdefer item_alloc.free(r_path);
        var done = false;
        var attempt: u32 = 0;
        while (attempt < 16 and !done) : (attempt += 1) {
            const alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789";
            for (name[2..8]) |*c| c.* = alphabet[rnd.uintLessThan(usize, alphabet.len)];
            name[1] = 'I';
            switch (writeInfo(v.dir.?, nm, orig, size, deleted)) {
                .SUCCESS => {},
                .OBJECT_NAME_COLLISION => continue,
                else => break,
            }
            name[1] = 'R';
            const rc = nt.rename(h, v.dir.?, nm, false);
            if (rc == .SUCCESS) {
                done = true;
                break;
            }
            name[1] = 'I';
            deleteAt(v.dir.?, nm);
            if (rc != .OBJECT_NAME_COLLISION) break;
        }
        if (!done) {
            try giveUp(&res, fallback, gpa, pi, i18n.t("改名进回收站失败（可能被占用）"));
            item_alloc.free(original);
            item_alloc.free(r_path);
            continue;
        }
        name[1] = 'R';
        v.free -|= size;
        @memcpy(r_path[0..v.bin.len], v.bin);
        r_path[v.bin.len] = '\\';
        @memcpy(r_path[v.bin.len + 1 ..], nm);
        out.appendAssumeCapacity(.{ .original = original, .r_path = r_path, .size = size, .deleted = deleted, .attrs = attrs, .identity = identity });
        if (checked) |c| c.completed[pi] = true;
        var zb: [core.path.max_len + 1]u16 = undefined;
        if (p.len < zb.len) {
            @memcpy(zb[0..p.len], p);
            zb[p.len] = 0;
            notify(if (attrs.DIRECTORY) SHCNE_RMDIR else SHCNE_DELETE, zb[0..p.len :0]);
        }
        res.moved += 1;
    }
    if (res.moved > 0) SHUpdateRecycleBinIcon();
    return res;
}

fn qpcNow() i64 {
    var v: i64 = 0;
    _ = windows.ntdll.RtlQueryPerformanceCounter(&v);
    return v;
}

fn fileSize(h: windows.HANDLE) u64 {
    var iosb: windows.IO_STATUS_BLOCK = undefined;
    var info: windows.FILE.STANDARD_INFORMATION = undefined;
    if (windows.ntdll.NtQueryInformationFile(h, &iosb, &info, @sizeOf(@TypeOf(info)), .Standard) != .SUCCESS) return 0;
    return @intCast(info.EndOfFile);
}

/// 写 `$I…`（v2 格式）。名字已存在时返回 OBJECT_NAME_COLLISION。
fn writeInfo(dir: windows.HANDLE, name: []const u16, original: []const u16, size: u64, deleted: i64) windows.NTSTATUS {
    const h = switch (nt.open(dir, name, .{ .SPECIFIC = .{ .FILE = .{ .WRITE_DATA = true } } }, .CREATE, .{ .non_dir = true }, .{ .NORMAL = true })) {
        .ok => |h| h,
        .err => |e| return e,
    };
    defer nt.close(h);
    var head: [28]u8 = undefined;
    std.mem.writeInt(u64, head[0..8], 2, .little);
    std.mem.writeInt(u64, head[8..16], size, .little);
    std.mem.writeInt(i64, head[16..24], deleted, .little);
    std.mem.writeInt(u32, head[24..28], @intCast(original.len + 1), .little);
    var w: u32 = 0;
    var ok = win32.WriteFile(h, &head, head.len, &w, null).toBool();
    const zero = [_]u16{0};
    if (ok) ok = win32.WriteFile(h, std.mem.sliceAsBytes(original).ptr, @intCast(original.len * 2), &w, null).toBool();
    if (ok) ok = win32.WriteFile(h, std.mem.sliceAsBytes(&zero).ptr, 2, &w, null).toBool();
    if (!ok) {
        _ = nt.markDelete(h, .posix);
        return .UNSUCCESSFUL;
    }
    return .SUCCESS;
}

fn deleteAt(dir: windows.HANDLE, name: []const u16) void {
    const h = switch (nt.open(dir, name, .{ .STANDARD = .{ .RIGHTS = .{ .DELETE = true } } }, .OPEN, .{ .non_dir = true }, .{})) {
        .ok => |h| h,
        .err => return,
    };
    defer nt.close(h);
    _ = nt.markDelete(h, .posix);
}
