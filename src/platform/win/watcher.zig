//! 监视当前目录的变化（别的程序新建、删除、改名、写入文件），触发自动刷新。
//!
//! ReadDirectoryChangesW + 重叠 I/O，在独立线程里等“有变化”和“停止”两个事件。
//! 不解析具体改了什么：任何变化都只发一条消息，UI 线程合并（150 ms 防抖）后静默重新扫描，
//! 保留选中项和滚动位置。一次扫描只要几毫秒（见状态栏），比按通知逐条增量修改更简单也不会出错。
//! 这一块没有自研替代可比：不监视就只能轮询，轮询既慢又费电。

const std = @import("std");
const windows = std.os.windows;
const win32 = @import("win32.zig");

pub const Watcher = struct {
    dir: windows.HANDLE,
    stop: windows.HANDLE,
    thread: std.Thread,

    /// 开始监视 `path`（以 0 结尾的 Win32 路径）。每次有变化就向 `hwnd` 投递 `msg`，wParam = `tag`。
    pub fn start(path: [*:0]const u16, hwnd: win32.HWND, msg: u32, tag: usize) ?*Watcher {
        const dir = win32.CreateFileW(path, win32.FILE_LIST_DIRECTORY, win32.FILE_SHARE_ALL, null, win32.OPEN_EXISTING, win32.FILE_FLAG_BACKUP_SEMANTICS | win32.FILE_FLAG_OVERLAPPED, null);
        if (dir == win32.INVALID_HANDLE_VALUE) return null;
        const stop = win32.CreateEventW(null, .TRUE, .FALSE, null) orelse {
            windows.CloseHandle(dir);
            return null;
        };
        const w = std.heap.page_allocator.create(Watcher) catch {
            windows.CloseHandle(stop);
            windows.CloseHandle(dir);
            return null;
        };
        w.* = .{ .dir = dir, .stop = stop, .thread = undefined };
        w.thread = std.Thread.spawn(.{ .stack_size = 64 * 1024 }, run, .{ w, hwnd, msg, tag }) catch {
            windows.CloseHandle(stop);
            windows.CloseHandle(dir);
            std.heap.page_allocator.destroy(w);
            return null;
        };
        return w;
    }

    pub fn destroy(w: *Watcher) void {
        _ = win32.SetEvent(w.stop);
        w.thread.join();
        windows.CloseHandle(w.stop);
        windows.CloseHandle(w.dir);
        std.heap.page_allocator.destroy(w);
    }

    fn run(w: *Watcher, hwnd: win32.HWND, msg: u32, tag: usize) void {
        const ev = win32.CreateEventW(null, .TRUE, .FALSE, null) orelse return;
        defer windows.CloseHandle(ev);
        var buf: [16 * 1024]u8 align(4) = undefined;
        const filter = win32.FILE_NOTIFY_CHANGE_FILE_NAME | win32.FILE_NOTIFY_CHANGE_DIR_NAME |
            win32.FILE_NOTIFY_CHANGE_ATTRIBUTES | win32.FILE_NOTIFY_CHANGE_SIZE | win32.FILE_NOTIFY_CHANGE_LAST_WRITE;
        while (true) {
            var ov: win32.OVERLAPPED = .{ .hEvent = ev };
            if (!win32.ReadDirectoryChangesW(w.dir, &buf, buf.len, .FALSE, filter, null, &ov, null).toBool()) return;
            const handles = [2]windows.HANDLE{ w.stop, ev };
            const r = win32.WaitForMultipleObjects(2, &handles, .FALSE, win32.INFINITE);
            if (r != win32.WAIT_OBJECT_0 + 1) {
                // 停止：取消挂起的读，并等它真正结束后才能释放 buf / ov
                _ = win32.CancelIoEx(w.dir, &ov);
                var n: u32 = 0;
                _ = win32.GetOverlappedResult(w.dir, &ov, &n, .TRUE);
                return;
            }
            var n: u32 = 0;
            // 失败（目录被删除）或缓冲区溢出（n == 0）都当作“有变化”，让 UI 重扫一次
            const ok = win32.GetOverlappedResult(w.dir, &ov, &n, .FALSE).toBool();
            _ = win32.PostMessageW(hwnd, msg, tag, 0);
            if (!ok) return;
        }
    }
};
