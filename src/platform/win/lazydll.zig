//! 用到时才加载的系统 DLL（LoadLibraryExW + GetProcAddress，只从 System32 找）。
//!
//! 导入表里的 DLL 在 main() 之前就全部加载（连同它们依赖的 DLL），每次启动都要花时间；
//! 网络相关的几个（ws2_32、iphlpapi、netapi32 转发到的 srvcli / wkscli / netutils…、mpr）
//! 只有打开“网络”时才用，所以改成第一次调用时再加载，启动时少加载几个 DLL。
//! LOAD_LIBRARY_SEARCH_SYSTEM32 = 0x800（libloaderapi.h）：不从程序目录、当前目录找，防 DLL 劫持。

const std = @import("std");
const win32 = @import("win32.zig");

extern "kernel32" fn LoadLibraryExW([*:0]const u16, ?*anyopaque, u32) callconv(.winapi) ?win32.HMODULE;
extern "kernel32" fn GetProcAddress(win32.HMODULE, [*:0]const u8) callconv(.winapi) ?*const anyopaque;
extern "kernel32" fn GetLastError() callconv(.winapi) u32;
extern "kernel32" fn SetLastError(u32) callconv(.winapi) void;

const LOAD_LIBRARY_SEARCH_SYSTEM32 = 0x800;

/// `dll` 里名叫 `name` 的函数，类型 F（函数指针）。加载失败返回 null；多个线程同时第一次调用也没关系（拿到的是同一个地址）。
pub fn Proc(comptime dll: []const u8, comptime name: [:0]const u8, comptime F: type) type {
    return struct {
        var addr: std.atomic.Value(usize) = .init(0);

        pub fn get() ?F {
            var a = addr.load(.acquire);
            if (a == 0) {
                // 第一次调用时才加载：不能弄乱调用方的“上一个错误”（WSAGetLastError 就是读它，
                // 调用方在 connect 失败以后第一次调 WSAGetLastError 时，这里正好要加载）
                const err = GetLastError();
                defer SetLastError(err);
                const m = LoadLibraryExW(std.unicode.utf8ToUtf16LeStringLiteral(dll), null, LOAD_LIBRARY_SEARCH_SYSTEM32) orelse return null;
                a = @intFromPtr(GetProcAddress(m, name) orelse return null);
                addr.store(a, .release);
            }
            return @ptrFromInt(a);
        }
    };
}
