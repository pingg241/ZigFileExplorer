//! 撤销 / 重做（Ctrl+Z / Ctrl+Y），和资源管理器一样针对文件操作：
//!   重命名、新建文件夹、移动（剪切粘贴）、复制、删除到回收站。
//!
//! 每做完一次操作记一条；撤销就做反向操作，成功后这条移到重做栈（复制的撤销是把副本删到回收站，
//! 没有重做，和资源管理器一致）。新的操作会清空重做栈。永久删除（Shift+Delete）不能撤销。
//! 交给系统处理的粘贴（有冲突、跨卷移动）由系统自己记撤销，这里不记。

const std = @import("std");
const core = @import("core");
const win32 = @import("../platform/win/win32.zig");
const recycle = @import("../platform/win/recycle.zig");
const recyclebin = @import("../platform/win/recyclebin.zig");
const App = @import("App.zig");

const Allocator = std.mem.Allocator;
const max_depth = 100;

pub const Op = union(enum) {
    /// 完整路径，一一对应（批量重命名时有多个）
    rename: struct { from: [][]u16, to: [][]u16 },
    new_folder: struct { dir: []u16, name: []u16 },
    move: struct { src_dir: []u16, dst_dir: []u16, names: [][]u16 },
    copy: struct { dst_dir: []u16, names: [][]u16 },
    recycle: []recycle.Entry,
    /// 自己删到回收站的条目（撤销就是把 `$R` 改名回原处）
    bin: []recyclebin.Item,

    pub fn deinit(op: *Op, gpa: Allocator) void {
        switch (op.*) {
            .rename => |r| {
                freeNames(gpa, r.from);
                freeNames(gpa, r.to);
            },
            .new_folder => |n| {
                gpa.free(n.dir);
                gpa.free(n.name);
            },
            .move => |m| {
                gpa.free(m.src_dir);
                gpa.free(m.dst_dir);
                freeNames(gpa, m.names);
            },
            .copy => |c| {
                gpa.free(c.dst_dir);
                freeNames(gpa, c.names);
            },
            .recycle => |e| recycle.freeEntries(gpa, e),
            .bin => |items| {
                for (items) |it| recyclebin.freeItem(it);
                gpa.free(items);
            },
        }
    }

    fn label(op: Op) []const u8 {
        return switch (op) {
            .rename => "重命名",
            .new_folder => "新建文件夹",
            .move => "移动",
            .copy => "复制",
            .recycle, .bin => "删除",
        };
    }
};

fn freeNames(gpa: Allocator, names: [][]u16) void {
    for (names) |n| gpa.free(n);
    gpa.free(names);
}

pub fn dupeNames(gpa: Allocator, names: []const []const u16) ![][]u16 {
    const out = try gpa.alloc([]u16, names.len);
    var n: usize = 0;
    errdefer {
        for (out[0..n]) |x| gpa.free(x);
        gpa.free(out);
    }
    for (names) |s| {
        out[n] = try gpa.dupe(u16, s);
        n += 1;
    }
    return out;
}

pub const Stack = struct {
    undo: std.ArrayList(Op) = .empty,
    redo: std.ArrayList(Op) = .empty,

    pub fn deinit(s: *Stack, gpa: Allocator) void {
        for (s.undo.items) |*op| op.deinit(gpa);
        for (s.redo.items) |*op| op.deinit(gpa);
        s.undo.deinit(gpa);
        s.redo.deinit(gpa);
    }

    /// 记一次刚做完的操作（拿走 `op` 的内存；失败时释放）。
    pub fn push(s: *Stack, gpa: Allocator, op: Op) void {
        var o = op;
        for (s.redo.items) |*r| r.deinit(gpa);
        s.redo.clearRetainingCapacity();
        if (s.undo.items.len >= max_depth) {
            var oldest = s.undo.orderedRemove(0);
            oldest.deinit(gpa);
        }
        s.undo.append(gpa, o) catch o.deinit(gpa);
    }
};

// ---------------------------------------------------------------- 执行

fn joinZ(buf: *[core.path.max_len + 1]u16, dir: []const u16, name: []const u16) ?[:0]u16 {
    const p = core.path.join(buf[0..core.path.max_len], dir, name) catch return null;
    buf[p.len] = 0;
    return buf[0..p.len :0];
}

fn baseName(p: []const u16) []const u16 {
    return p[(if (std.mem.lastIndexOfScalar(u16, p, '\\')) |i| i + 1 else 0)..];
}

/// `from[i]` 改名成 `to[i]`（完整路径），返回成功的个数。
fn renameAll(gpa: Allocator, from: []const []u16, to: []const []u16) usize {
    const a = gpa.create([core.path.max_len + 1]u16) catch return 0;
    defer gpa.destroy(a);
    const b = gpa.create([core.path.max_len + 1]u16) catch return 0;
    defer gpa.destroy(b);
    var ok: usize = 0;
    for (from, to) |f, t| {
        if (f.len > core.path.max_len or t.len > core.path.max_len) continue;
        @memcpy(a[0..f.len], f);
        a[f.len] = 0;
        @memcpy(b[0..t.len], t);
        b[t.len] = 0;
        if (win32.MoveFileExW(a[0..f.len :0], b[0..t.len :0], 0).toBool()) ok += 1;
    }
    return ok;
}

fn moveNames(gpa: Allocator, from_dir: []const u16, to_dir: []const u16, names: []const []u16) usize {
    const a = gpa.create([core.path.max_len + 1]u16) catch return 0;
    defer gpa.destroy(a);
    const b = gpa.create([core.path.max_len + 1]u16) catch return 0;
    defer gpa.destroy(b);
    var ok: usize = 0;
    for (names) |n| {
        const pa = joinZ(a, from_dir, n) orelse continue;
        const pb = joinZ(b, to_dir, n) orelse continue;
        // 不带 REPLACE_EXISTING：原处又有了同名的东西就不动它
        if (win32.MoveFileExW(pa, pb, 0).toBool()) ok += 1;
    }
    return ok;
}

pub fn undo(self: *App) void {
    self.endRename(true);
    var op = self.undo.undo.pop() orelse return self.setNotice("没有可以撤销的操作", .{}, false);
    const gpa = self.gpa;
    const what = op.label();
    var buf: [core.path.max_len + 1]u16 = undefined;
    var keep_for_redo = false;
    var focus_dir: ?[]const u16 = null;
    var select: ?[]const u16 = null;
    switch (op) {
        .rename => |r| {
            const ok = renameAll(gpa, r.to, r.from);
            if (ok == 0) return fail(self, &op, what);
            keep_for_redo = ok == r.from.len;
            focus_dir = core.path.parent(r.from[0]);
            select = baseName(r.from[0]);
        },
        .new_folder => |n| {
            const p = joinZ(&buf, n.dir, n.name) orelse return fail(self, &op, what);
            // 只删空文件夹：里面已经放了东西就不撤销（资源管理器会问，这里保守一点）
            if (!win32.RemoveDirectoryW(p).toBool()) {
                op.deinit(gpa);
                return self.setNotice("没有撤销新建文件夹：文件夹不是空的或已被占用", .{}, true);
            }
            keep_for_redo = true;
            focus_dir = n.dir;
        },
        .move => |m| {
            const ok = moveNames(gpa, m.dst_dir, m.src_dir, m.names);
            if (ok == 0) return fail(self, &op, what);
            keep_for_redo = ok == m.names.len;
            focus_dir = m.src_dir;
            if (m.names.len > 0) select = m.names[0];
        },
        .copy => |c| {
            var paths: std.ArrayList([:0]const u16) = .empty;
            defer {
                for (paths.items) |p| gpa.free(p);
                paths.deinit(gpa);
            }
            for (c.names) |n| {
                const p = joinZ(&buf, c.dst_dir, n) orelse continue;
                if (win32.GetFileAttributesW(p) == win32.INVALID_FILE_ATTRIBUTES) continue;
                const d = gpa.dupeSentinel(u16, p, 0) catch continue;
                paths.append(gpa, d) catch gpa.free(d);
            }
            if (paths.items.len > 0) {
                const res = recycle.recycle(gpa, self.hwnd, paths.items, false) catch return fail(self, &op, what);
                recycle.freeEntries(gpa, res.entries);
            }
            focus_dir = c.dst_dir;
        },
        .recycle => |entries| {
            const ok = recycle.restore(self.hwnd, entries);
            if (ok == 0) return fail(self, &op, what);
            keep_for_redo = ok == entries.len;
            if (entries.len > 0) focus_dir = core.path.parent(entries[0].original);
        },
        .bin => |items| {
            const r = recyclebin.restore(items);
            if (r.restored == 0) return fail(self, &op, what);
            keep_for_redo = r.restored == items.len;
            if (items.len > 0) focus_dir = core.path.parent(items[0].original);
        },
    }
    self.setNotice("已撤销{s}", .{what}, false);
    refreshIf(self, focus_dir, select);
    if (keep_for_redo) {
        self.undo.redo.append(gpa, op) catch op.deinit(gpa);
    } else op.deinit(gpa);
}

pub fn redo(self: *App) void {
    self.endRename(true);
    var op = self.undo.redo.pop() orelse return self.setNotice("没有可以重做的操作", .{}, false);
    const gpa = self.gpa;
    const what = op.label();
    var buf: [core.path.max_len + 1]u16 = undefined;
    var focus_dir: ?[]const u16 = null;
    var select: ?[]const u16 = null;
    switch (op) {
        .rename => |r| {
            if (renameAll(gpa, r.from, r.to) != r.from.len) return fail(self, &op, what);
            focus_dir = core.path.parent(r.to[0]);
            select = baseName(r.to[0]);
        },
        .new_folder => |n| {
            const p = joinZ(&buf, n.dir, n.name) orelse return fail(self, &op, what);
            if (!win32.CreateDirectoryW(p, null).toBool()) return fail(self, &op, what);
            focus_dir = n.dir;
            select = n.name;
        },
        .move => |m| {
            if (moveNames(gpa, m.src_dir, m.dst_dir, m.names) != m.names.len) return fail(self, &op, what);
            focus_dir = m.dst_dir;
            if (m.names.len > 0) select = m.names[0];
        },
        .copy => return fail(self, &op, what), // 不会进重做栈
        .bin => |items| return redoBin(self, &op, items),
        .recycle => |entries| {
            // 再删一次：回收站里的旧条目已经还原，换成这次的新条目
            const paths = gpa.alloc([:0]const u16, entries.len) catch return fail(self, &op, what);
            defer gpa.free(paths);
            for (entries, paths) |e, *p| p.* = e.original;
            const res = recycle.recycle(gpa, self.hwnd, paths, false) catch return fail(self, &op, what);
            if (entries.len > 0) focus_dir = core.path.parent(entries[0].original);
            self.setNotice("已重做{s}", .{what}, false);
            refreshIf(self, focus_dir, null);
            op.deinit(gpa);
            if (res.entries.len > 0) {
                self.undo.undo.append(gpa, .{ .recycle = res.entries }) catch recycle.freeEntries(gpa, res.entries);
            } else gpa.free(res.entries);
            return;
        },
    }
    self.setNotice("已重做{s}", .{what}, false);
    refreshIf(self, focus_dir, select);
    self.undo.undo.append(gpa, op) catch op.deinit(gpa);
}

/// 重做“自己删到回收站”：按原路径再删一次（换成新的 `$R`），删不了的交给 Shell。
fn redoBin(self: *App, op: *Op, items: []recyclebin.Item) void {
    const gpa = self.gpa;
    defer op.deinit(gpa);
    const paths = gpa.alloc([:0]const u16, items.len) catch return;
    defer gpa.free(paths);
    const bufs = gpa.alloc(u16, total: {
        var t: usize = 0;
        for (items) |it| t += it.original.len + 1;
        break :total t;
    }) catch return;
    defer gpa.free(bufs);
    var at: usize = 0;
    for (items, paths) |it, *p| {
        @memcpy(bufs[at..][0..it.original.len], it.original);
        bufs[at + it.original.len] = 0;
        p.* = bufs[at .. at + it.original.len :0];
        at += it.original.len + 1;
    }
    _ = pushRecycled(self, paths, false, .redo) catch |e| return self.report(e);
    self.setNotice("已重做删除", .{}, false);
    if (items.len > 0) refreshIf(self, core.path.parent(items[0].original), null);
}

pub const Why = enum { new, redo };

/// 新操作清空重做栈；重做出来的操作直接回到撤销栈，不动剩下的重做。
fn record(self: *App, op: Op, why: Why) void {
    switch (why) {
        .new => self.undo.push(self.gpa, op),
        .redo => {
            var o = op;
            self.undo.undo.append(self.gpa, o) catch o.deinit(self.gpa);
        },
    }
}

/// 把 `paths` 删到回收站并记一条撤销：本地 NTFS 自己做（`recyclebin.moveToBin`），其余交给 Shell。
/// 返回自己做不了的第一个原因（全部自己做完时为空）。
pub fn pushRecycled(self: *App, paths: []const [:0]const u16, confirm: bool, why: Why) ![]const u8 {
    const gpa = self.gpa;
    var items: std.ArrayList(recyclebin.Item) = .empty;
    errdefer {
        for (items.items) |it| recyclebin.freeItem(it);
        items.deinit(gpa);
    }
    var fallback: std.ArrayList(usize) = .empty;
    defer fallback.deinit(gpa);
    const res = try recyclebin.moveToBin(gpa, paths, &items, &fallback);
    if (items.items.len > 0) {
        const owned = try items.toOwnedSlice(gpa);
        record(self, .{ .bin = owned }, why);
    } else items.deinit(gpa);
    if (fallback.items.len == 0) return "";
    const rest = try gpa.alloc([:0]const u16, fallback.items.len);
    defer gpa.free(rest);
    for (fallback.items, rest) |i, *r| r.* = paths[i];
    const sr = try recycle.recycle(gpa, self.hwnd, rest, confirm);
    if (sr.entries.len > 0) {
        record(self, .{ .recycle = sr.entries }, why);
    } else gpa.free(sr.entries);
    return res.reason;
}

fn fail(self: *App, op: *Op, what: []const u8) void {
    op.deinit(self.gpa);
    self.setNotice("无法撤销/重做{s}：文件可能已被移动、改名或占用", .{what}, true);
}

/// 操作的文件夹就是当前文件夹时刷新（并选中涉及的条目）；文件夹监视也会刷新，这里只是更快、能选中。
fn refreshIf(self: *App, dir: ?[]const u16, select: ?[]const u16) void {
    const d = dir orelse return;
    if (self.search.active or !App.eqlIgnoreCase(self.path.items, d)) return;
    if (select) |s| self.keepOnly(s, false);
    self.reloadSilent();
}
