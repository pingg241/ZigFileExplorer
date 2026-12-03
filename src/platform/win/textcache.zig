//! 文字排版缓存：同一段文字、同一个格式、同一个框大小，排一次（IDWriteTextLayout）反复画。
//!
//! ID2D1RenderTarget::DrawText 每次调用都会在内部新建一个文字布局，把分段、字体回退、字形整形全做一遍
//! （https://learn.microsoft.com/en-us/windows/win32/api/d2d1/nf-d2d1-id2d1rendertarget-drawtext 的 Remarks：
//! 要反复画同一段文字时应该用 DrawTextLayout）。详细信息视图里“类型”“大小”“修改日期”大量重复，
//! 名字在滚动时也会连续好几帧出现，所以按内容缓存布局，画的时候用 DrawTextLayout。
//!
//! 格式（TextFormat）在程序运行期间不会被改也不会被释放（App.Gfx 里创建一次），所以用它的地址当键的一部分是安全的。

const std = @import("std");
const dwrite = @import("dwrite.zig");

/// 超过这么多条就在下一帧开始时清掉上一帧没用到的。
pub const soft_cap = 1024;

const Key = struct {
    fmt: usize,
    w: u32,
    h: u32,
    text: []const u16,
};

const Ctx = struct {
    pub fn hash(_: Ctx, k: Key) u64 {
        var h = std.hash.Wyhash.init(0);
        h.update(std.mem.asBytes(&k.fmt));
        h.update(std.mem.asBytes(&k.w));
        h.update(std.mem.asBytes(&k.h));
        h.update(std.mem.sliceAsBytes(k.text));
        return h.final();
    }
    pub fn eql(_: Ctx, a: Key, b: Key) bool {
        return a.fmt == b.fmt and a.w == b.w and a.h == b.h and std.mem.eql(u16, a.text, b.text);
    }
};

const Entry = struct {
    layout: *dwrite.TextLayout,
    used: u32,
};

pub const Cache = struct {
    map: std.HashMapUnmanaged(Key, Entry, Ctx, 80) = .empty,
    frame: u32 = 0,
    /// 本帧新排版的条数（基准里看命中率用）
    misses: u32 = 0,

    pub fn deinit(c: *Cache, gpa: std.mem.Allocator) void {
        var it = c.map.iterator();
        while (it.next()) |kv| {
            kv.value_ptr.layout.release();
            gpa.free(kv.key_ptr.text);
        }
        c.map.deinit(gpa);
    }

    /// 每帧开始时调用：条数超过上限就把上一帧和这一帧都没用到的布局释放掉。
    pub fn beginFrame(c: *Cache, gpa: std.mem.Allocator) void {
        c.frame +%= 1;
        c.misses = 0;
        if (c.map.count() <= soft_cap) return;
        var stale: std.ArrayList(Key) = .empty;
        defer stale.deinit(gpa);
        var it = c.map.iterator();
        while (it.next()) |kv| {
            if (c.frame -% kv.value_ptr.used > 1) stale.append(gpa, kv.key_ptr.*) catch break;
        }
        for (stale.items) |k| {
            const kv = c.map.fetchRemove(k) orelse continue;
            kv.value.layout.release();
            gpa.free(kv.key.text);
        }
    }

    /// 取（或新建）这段文字在 w×h 框里的布局。建不出来（例如框宽是负数）返回 null，调用方照旧用 DrawText。
    pub fn get(c: *Cache, gpa: std.mem.Allocator, dw: *dwrite.Factory, text: []const u16, fmt: *dwrite.TextFormat, w: f32, h: f32) ?*dwrite.TextLayout {
        if (!(w >= 0 and h >= 0)) return null;
        const probe: Key = .{ .fmt = @intFromPtr(fmt), .w = @bitCast(w), .h = @bitCast(h), .text = text };
        const gop = c.map.getOrPut(gpa, probe) catch return null;
        if (gop.found_existing) {
            gop.value_ptr.used = c.frame;
            return gop.value_ptr.layout;
        }
        // 新条目：文字复制一份当键（调用方的缓冲区下一行就会被覆盖）
        const owned = gpa.dupe(u16, text) catch {
            c.map.removeByPtr(gop.key_ptr);
            return null;
        };
        const layout = dw.createTextLayout(text, fmt, w, h) catch {
            gpa.free(owned);
            c.map.removeByPtr(gop.key_ptr);
            return null;
        };
        gop.key_ptr.text = owned;
        gop.value_ptr.* = .{ .layout = layout, .used = c.frame };
        c.misses += 1;
        return layout;
    }
};
