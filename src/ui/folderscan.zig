//! 导航树 / 地址栏只扫描子文件夹。后台通过窗口信箱交回结果，不在消息里传指针。
const std = @import("std");
const core = @import("core");
const win32 = @import("../platform/win/win32.zig");
const dirscan = @import("../platform/win/dirscan.zig");

pub const WM_DONE = win32.WM_APP + 33;
pub const Kind = enum { sidebar, address };
const max_running = 4;
const max_remote = 2; // 给本地目录保留线程，离线共享或冷启动的 WSL 不会占满。

pub const Mailbox = struct {
    gpa: std.mem.Allocator,
    hwnd: win32.HWND,
    lock: win32.SRWLOCK = .{},
    closed: bool = false,
    running: usize = 0, // closed 后最后一个工作线程释放信箱
    running_remote: usize = 0,
    serial: u64 = 0,
    done: ?*Job = null,

    pub fn create(gpa: std.mem.Allocator, hwnd: win32.HWND) !*Mailbox {
        const m = try gpa.create(Mailbox);
        m.* = .{ .gpa = gpa, .hwnd = hwnd };
        return m;
    }

    pub fn close(m: *Mailbox) void {
        const gpa = m.gpa;
        win32.AcquireSRWLockExclusive(&m.lock);
        m.closed = true;
        var done = m.done;
        m.done = null;
        const free_mailbox = m.running == 0;
        win32.ReleaseSRWLockExclusive(&m.lock);
        while (done) |j| {
            done = j.next;
            j.destroy();
        }
        if (free_mailbox) gpa.destroy(m);
    }

    pub fn takeDone(m: *Mailbox) ?*Job {
        win32.AcquireSRWLockExclusive(&m.lock);
        defer win32.ReleaseSRWLockExclusive(&m.lock);
        const done = m.done;
        m.done = null;
        return done;
    }

    pub fn start(m: *Mailbox, kind: Kind, dir: []const u16, filter: core.dirinfo.DirectoryFilter) !u64 {
        const path_kind = core.path.kind(dir);
        const remote = path_kind == .unc or path_kind == .unc_root;
        win32.AcquireSRWLockExclusive(&m.lock);
        if (m.running >= max_running or (remote and m.running_remote >= max_remote)) {
            win32.ReleaseSRWLockExclusive(&m.lock);
            return error.FolderScanBusy;
        }
        m.serial +%= 1;
        const id = m.serial;
        m.running += 1;
        if (remote) m.running_remote += 1;
        win32.ReleaseSRWLockExclusive(&m.lock);
        errdefer {
            win32.AcquireSRWLockExclusive(&m.lock);
            m.running -= 1;
            if (remote) m.running_remote -= 1;
            win32.ReleaseSRWLockExclusive(&m.lock);
        }
        const j = try m.gpa.create(Job);
        errdefer m.gpa.destroy(j);
        const path = try m.gpa.dupe(u16, dir);
        errdefer m.gpa.free(path);
        j.* = .{ .mailbox = m, .gpa = m.gpa, .id = id, .kind = kind, .path = path, .filter = filter, .remote = remote };
        const t = try std.Thread.spawn(.{ .stack_size = 256 * 1024 }, Job.run, .{j});
        t.detach();
        return id;
    }
};

pub const Job = struct {
    mailbox: *Mailbox,
    gpa: std.mem.Allocator,
    id: u64,
    kind: Kind,
    path: []u16,
    filter: core.dirinfo.DirectoryFilter,
    remote: bool,
    list: core.entries.List = .{ .show_all = true },
    failure: ?anyerror = null,
    next: ?*Job = null,

    pub fn destroy(j: *Job) void {
        j.list.deinit(j.gpa);
        j.gpa.free(j.path);
        j.gpa.destroy(j);
    }

    fn scan(j: *Job) !void {
        const nt_buf = try j.gpa.alloc(u16, core.path.max_len + 8);
        defer j.gpa.free(nt_buf);
        const nt = try core.path.toNt(nt_buf, j.path);
        const buf = try j.gpa.alignedAlloc(u8, .@"8", dirscan.buffer_size);
        defer j.gpa.free(buf);
        const never: std.atomic.Value(u32) = .init(0);
        try dirscan.scanDirectories(j.gpa, nt, &j.list, buf[0..dirscan.buffer_size], .{ .current = &never, .mine = 0 }, j.filter);
        try j.list.sort(j.gpa, .name, .asc);
    }

    fn run(j: *Job) void {
        j.scan() catch |e| {
            j.failure = e;
        };
        const m = j.mailbox;
        const gpa = j.gpa;
        win32.AcquireSRWLockExclusive(&m.lock);
        m.running -= 1;
        if (j.remote) m.running_remote -= 1;
        const queued = !m.closed and (m.done != null or win32.PostMessageW(m.hwnd, WM_DONE, 0, 0).toBool());
        if (queued) {
            j.next = m.done;
            m.done = j;
        }
        const free_mailbox = m.closed and m.running == 0;
        win32.ReleaseSRWLockExclusive(&m.lock);
        if (!queued) j.destroy();
        if (free_mailbox) gpa.destroy(m);
    }
};
