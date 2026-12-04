//! 撤销 / 重做（Ctrl+Z / Ctrl+Y），和资源管理器一样针对文件操作：
//!   重命名、新建文件夹、移动（剪切粘贴）、复制、删除到回收站。
//!
//! 每做完一次操作记一条；撤销就做反向操作，成功后这条移到重做栈（复制的撤销是把副本删到回收站，
//! 没有重做，和资源管理器一致）。新的操作会清空重做栈。永久删除（Shift+Delete）不能撤销。
//! 交给系统处理的粘贴（有冲突、跨卷移动）由系统自己记撤销，这里不记。

const std = @import("std");
const core = @import("core");
const i18n = core.i18n;
const win32 = @import("../platform/win/win32.zig");
const recycle = @import("../platform/win/recycle.zig");
const recyclebin = @import("../platform/win/recyclebin.zig");
const App = @import("App.zig");
pub const Identity = @import("../platform/win/fileidentity.zig").Identity;

const Allocator = std.mem.Allocator;
const max_depth = 100;

pub const Op = union(enum) {
    /// 完整路径，一一对应（批量重命名时有多个）
    rename: struct { from: [][]u16, to: [][]u16, ids: []?Identity },
    new_folder: struct { dir: []u16, name: []u16 },
    move: struct { src_dir: []u16, dst_dir: []u16, names: [][]u16, ids: []?Identity },
    copy: struct { dst_dir: []u16, names: [][]u16, ids: []?Identity },
    recycle: []recycle.Entry,
    /// 自己删到回收站的条目（撤销就是把 `$R` 改名回原处）
    bin: []recyclebin.Item,

    pub fn deinit(op: *Op, gpa: Allocator) void {
        switch (op.*) {
            .rename => |r| {
                freeNames(gpa, r.from);
                freeNames(gpa, r.to);
                gpa.free(r.ids);
            },
            .new_folder => |n| {
                gpa.free(n.dir);
                gpa.free(n.name);
            },
            .move => |m| {
                gpa.free(m.src_dir);
                gpa.free(m.dst_dir);
                freeNames(gpa, m.names);
                gpa.free(m.ids);
            },
            .copy => |c| {
                gpa.free(c.dst_dir);
                freeNames(gpa, c.names);
                gpa.free(c.ids);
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
            .rename => i18n.t("重命名"),
            .new_folder => i18n.t("新建文件夹"),
            .move => i18n.t("移动"),
            .copy => i18n.t("复制"),
            .recycle, .bin => i18n.t("删除"),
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

const Slot = struct {
    active: bool = true,
    id: ?Identity,
};

/// 部分撤销/重做时两边共享路径，分别记下仍可操作的项目。
const Shared = struct {
    op: Op,
    refs: usize = 1,
    parent: ?Identity = null,
};

const Record = struct {
    data: *Shared,
    slots: []Slot,

    fn create(gpa: Allocator, op: Op) !Record {
        const n = switch (op) {
            .rename => |r| r.to.len,
            .new_folder => 1,
            .move => |m| m.names.len,
            .copy => |c| c.names.len,
            .recycle => |entries| entries.len,
            .bin => |items| items.len,
        };
        const data = try gpa.create(Shared);
        errdefer gpa.destroy(data);
        const slots = try gpa.alloc(Slot, n);
        data.* = .{ .op = op };
        for (slots, 0..) |*slot, i| {
            slot.* = .{ .id = switch (op) {
                .rename => |r| r.ids[i],
                .new_folder => |d| childIdentity(d.dir, d.name),
                .move => |m| m.ids[i],
                .copy => |c| c.ids[i],
                .recycle => |entries| entries[i].identity,
                .bin => |items| items[i].identity,
            } };
        }
        switch (data.op) {
            .rename => |*r| {
                gpa.free(r.ids);
                r.ids = &.{};
            },
            .copy => |*c| {
                gpa.free(c.ids);
                c.ids = &.{};
            },
            .move => |*m| {
                gpa.free(m.ids);
                m.ids = &.{};
            },
            else => {},
        }
        if (op == .new_folder) data.parent = Identity.at(op.new_folder.dir);
        return .{ .data = data, .slots = slots };
    }

    fn deinit(r: Record, gpa: Allocator) void {
        gpa.free(r.slots);
        r.data.refs -= 1;
        if (r.data.refs == 0) {
            r.data.op.deinit(gpa);
            gpa.destroy(r.data);
        }
    }
};

pub const Stack = struct {
    undo: std.ArrayList(Record) = .empty,
    redo: std.ArrayList(Record) = .empty,
    busy: bool = false,
    revision: u64 = 0,

    pub fn deinit(s: *Stack, gpa: Allocator) void {
        for (s.undo.items) |r| r.deinit(gpa);
        for (s.redo.items) |r| r.deinit(gpa);
        s.undo.deinit(gpa);
        s.redo.deinit(gpa);
    }

    pub fn push(s: *Stack, gpa: Allocator, op: Op) void {
        s.revision +%= 1;
        for (s.redo.items) |r| r.deinit(gpa);
        s.redo.clearRetainingCapacity();
        pushRecord(&s.undo, gpa, op);
    }
};

fn pushRecord(list: *std.ArrayList(Record), gpa: Allocator, op: Op) void {
    const r = Record.create(gpa, op) catch {
        var abandoned = op;
        abandoned.deinit(gpa);
        return;
    };
    if (list.items.len >= max_depth) list.orderedRemove(0).deinit(gpa);
    list.append(gpa, r) catch r.deinit(gpa);
}

// ---------------------------------------------------------------- 执行

fn joinZ(buf: *[core.path.max_len + 1]u16, dir: []const u16, name: []const u16) ?[:0]u16 {
    const p = core.path.join(buf[0..core.path.max_len], dir, name) catch return null;
    buf[p.len] = 0;
    return buf[0..p.len :0];
}

pub fn childIdentity(dir: []const u16, name: []const u16) ?Identity {
    var buf: [core.path.max_len + 1]u16 = undefined;
    return Identity.at(joinZ(&buf, dir, name) orelse return null);
}

fn pathZ(buf: *[core.path.max_len + 1]u16, path: []const u16) ?[:0]u16 {
    if (path.len >= buf.len) return null;
    @memcpy(buf[0..path.len], path);
    buf[path.len] = 0;
    return buf[0..path.len :0];
}

const Change = enum { changed, retry, stale };
const Direction = enum { undo, redo };

fn renameChecked(from: [:0]const u16, to: [:0]const u16, id: ?Identity) Change {
    if (!Identity.matches(id, from)) return .stale;
    // 不允许覆盖；路径身份检查不等于原子改名。
    return if (win32.MoveFileExW(from, to, 0).toBool()) .changed else .retry;
}

fn changeOne(r: Record, i: usize, dir: Direction, next: *Slot) Change {
    var a: [core.path.max_len + 1]u16 = undefined;
    var b: [core.path.max_len + 1]u16 = undefined;
    const id = r.slots[i].id;
    return switch (r.data.op) {
        .rename => |p| renameChecked(
            pathZ(&a, if (dir == .undo) p.to[i] else p.from[i]) orelse return .retry,
            pathZ(&b, if (dir == .undo) p.from[i] else p.to[i]) orelse return .retry,
            id,
        ),
        .move => |m| renameChecked(
            joinZ(&a, if (dir == .undo) m.dst_dir else m.src_dir, m.names[i]) orelse return .retry,
            joinZ(&b, if (dir == .undo) m.src_dir else m.dst_dir, m.names[i]) orelse return .retry,
            id,
        ),
        .new_folder => |d| blk: {
            const p = joinZ(&a, d.dir, d.name) orelse return .retry;
            if (!Identity.matches(r.data.parent, d.dir)) return .stale;
            if (dir == .undo) {
                if (!Identity.matches(id, p)) return .stale;
                break :blk if (win32.RemoveDirectoryW(p).toBool()) .changed else .retry;
            }
            if (!win32.CreateDirectoryW(p, null).toBool()) return .retry;
            next.id = Identity.at(p);
            break :blk .changed;
        },
        .recycle => |entries| blk: {
            const e = entries[i];
            if (id == null) return .stale;
            break :blk switch (recycle.restoreChecked(e)) {
                .restored => .changed,
                .stale => .stale,
                .blocked => .retry,
            };
        },
        .bin => |items| blk: {
            const item = items[i];
            if (!Identity.matches(id, item.r_path)) return .stale;
            break :blk if (recyclebin.restore(items[i .. i + 1]).restored == 1) .changed else .retry;
        },
        .copy => unreachable,
    };
}

const Outcome = struct {
    changed: usize = 0,
    stale: usize = 0,
    retry: usize = 0,
    aborted: bool = false,
    first_changed: ?usize = null,

    fn markChanged(result: *Outcome, i: usize) void {
        if (result.first_changed == null) result.first_changed = i;
        result.changed += 1;
    }
};

fn applyDelete(self: *App, r: Record, opposite: *std.ArrayList(Record)) !Outcome {
    const gpa = self.gpa;
    const paths = try gpa.alloc([:0]const u16, r.slots.len);
    defer gpa.free(paths);
    const indices = try gpa.alloc(usize, r.slots.len);
    defer gpa.free(indices);
    const expected = try gpa.alloc(Identity, r.slots.len);
    defer gpa.free(expected);
    const completed = try gpa.alloc(bool, r.slots.len);
    defer gpa.free(completed);
    var n: usize = 0;
    defer for (paths[0..n]) |p| gpa.free(p);

    var result: Outcome = .{};
    var buf: [core.path.max_len + 1]u16 = undefined;
    for (r.slots, 0..) |slot, i| {
        if (!slot.active) continue;
        const op = r.data.op;
        const path: []const u16 = switch (op) {
            .copy => |c| joinZ(&buf, c.dst_dir, c.names[i]) orelse {
                result.retry += 1;
                continue;
            },
            .bin => |items| items[i].original,
            .recycle => |entries| entries[i].original,
            else => unreachable,
        };
        if (!Identity.matches(slot.id, path)) {
            r.slots[i].active = false;
            result.stale += 1;
            continue;
        }
        paths[n] = gpa.dupeSentinel(u16, path, 0) catch {
            result.retry += 1;
            continue;
        };
        expected[n] = slot.id.?;
        indices[n] = i;
        n += 1;
    }

    if (n == 0) return result;
    // 本地删除的重做继续走本地回收站，保住随后撤销所需的 $R 路径和身份。
    // 如果本地回收站现在不可用，不降级为可能无法记录撤销的删除，保留未完成项。
    var local: std.ArrayList(recyclebin.Item) = .empty;
    defer recyclebin.freeItems(gpa, &local);
    var fallback: std.ArrayList(usize) = .empty;
    defer fallback.deinit(gpa);
    const sr = if (r.data.op == .bin) blk: {
        _ = recyclebin.moveToBinChecked(gpa, paths[0..n], expected[0..n], completed[0..n], &local, &fallback) catch null;
        if (local.items.len > 0) {
            if (local.toOwnedSlice(gpa)) |entries| {
                pushRecord(opposite, gpa, .{ .bin = entries });
            } else |_| {}
        }
        break :blk null;
    } else recycle.recycleChecked(gpa, self.hwnd, paths[0..n], expected[0..n], completed[0..n]) catch null;
    for (completed[0..n], indices[0..n]) |done, i| {
        if (done) {
            r.slots[i].active = false;
            result.markChanged(i);
        } else result.retry += 1;
    }
    if (sr) |s| {
        result.aborted = s.aborted;
        if (r.data.op != .copy and s.entries.len > 0) {
            pushRecord(opposite, gpa, .{ .recycle = s.entries });
        } else recycle.freeEntries(gpa, s.entries);
    }
    return result;
}

pub fn undo(self: *App) void {
    runHistory(self, .undo);
}

pub fn redo(self: *App) void {
    runHistory(self, .redo);
}

fn runHistory(self: *App, dir: Direction) void {
    // IFileOperation 的模态界面会泵消息；不允许历史操作重入。
    if (self.undo.busy) return;
    self.undo.busy = true;
    defer self.undo.busy = false;
    self.endRename(true);
    const revision = self.undo.revision;
    const gpa = self.gpa;
    const which: []const u8 = if (dir == .undo) i18n.t("撤销") else i18n.t("重做");
    const list = if (dir == .undo) &self.undo.undo else &self.undo.redo;
    const opposite = if (dir == .undo) &self.undo.redo else &self.undo.undo;
    const r = list.pop() orelse return self.setNotice("没有可以{s}的操作", .{which}, false);
    const op = r.data.op;
    const what = op.label();

    var result: Outcome = .{};
    if (op == .copy or (dir == .redo and (op == .recycle or op == .bin))) {
        result = applyDelete(self, r, opposite) catch {
            list.append(gpa, r) catch r.deinit(gpa);
            return self.setNotice("无法{s}{s}：没有足够内存", .{ which, what }, true);
        };
    } else {
        const next = gpa.dupe(Slot, r.slots) catch {
            list.append(gpa, r) catch r.deinit(gpa);
            return self.setNotice("无法{s}{s}：没有足够内存", .{ which, what }, true);
        };
        for (r.slots, next, 0..) |*slot, *new, i| {
            new.active = false;
            if (!slot.active) continue;
            switch (changeOne(r, i, dir, new)) {
                .changed => {
                    slot.active = false;
                    new.active = true;
                    result.markChanged(i);
                },
                .retry => result.retry += 1,
                .stale => {
                    slot.active = false;
                    result.stale += 1;
                },
            }
        }
        if (result.changed > 0 and (dir != .undo or revision == self.undo.revision)) {
            r.data.refs += 1;
            const other: Record = .{ .data = r.data, .slots = next };
            opposite.append(gpa, other) catch other.deinit(gpa);
        } else gpa.free(next);
    }

    if (result.first_changed) |i| {
        const focus_dir: ?[]const u16 = switch (op) {
            .rename => |p| core.path.parent(if (dir == .undo) p.from[i] else p.to[i]),
            .new_folder => |d| d.dir,
            .move => |m| if (dir == .undo) m.src_dir else m.dst_dir,
            .copy => |c| c.dst_dir,
            .recycle => |e| core.path.parent(e[i].original),
            .bin => |items| core.path.parent(items[i].original),
        };
        const select: ?[]const u16 = switch (op) {
            .rename => |p| baseName(if (dir == .undo) p.from[i] else p.to[i]),
            .new_folder => |d| if (dir == .redo) d.name else null,
            .move => |m| m.names[i],
            else => null,
        };
        refreshIf(self, focus_dir, select);
    }
    if (result.retry > 0 or result.stale > 0 or result.aborted) {
        self.setNotice("{s}{s}：已处理 {d} 项；身份已变或无法核对 {d} 项；未完成 {d} 项{s}", .{
            which, what, result.changed, result.stale, result.retry,
            if (result.aborted) i18n.t("（已取消）") else "",
        }, true);
    } else if (result.changed > 0) {
        self.setNotice("已{s}{s}", .{ which, what }, false);
    }
    if (result.retry > 0 and (dir != .redo or revision == self.undo.revision)) {
        list.append(gpa, r) catch r.deinit(gpa);
    } else r.deinit(gpa);
}

fn baseName(p: []const u16) []const u16 {
    return p[(if (std.mem.lastIndexOfScalar(u16, p, '\\')) |i| i + 1 else 0)..];
}

pub const Why = enum { new, redo };

/// 新操作清空重做栈；重做出来的操作直接回到撤销栈，不动剩下的重做。
fn record(self: *App, op: Op, why: Why) void {
    switch (why) {
        .new => self.undo.push(self.gpa, op),
        .redo => pushRecord(&self.undo.undo, self.gpa, op),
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

/// 操作的文件夹就是当前文件夹时刷新（并选中涉及的条目）；文件夹监视也会刷新，这里只是更快、能选中。
fn refreshIf(self: *App, dir: ?[]const u16, select: ?[]const u16) void {
    const d = dir orelse return;
    if (self.search.active or !App.eqlIgnoreCase(self.path.items, d)) return;
    if (select) |s| self.keepOnly(s, false);
    self.reloadSilent();
}
