//! 整卷文件名索引（NTFS 上从 MFT 读出来，见 platform/win/mft.zig）。
//!
//! 每个文件 / 文件夹一条，按列存，每条只有 12 字节：
//!   * parent：父文件夹的下标（建完时就解析好，不再存 FRN；父亲是卷根目录记 at_root，找不到记 none）；
//!   * meta：高 16 位是 FRN 的序号（记录重用时加一），低 16 位是属性；
//!   * name：名字的编号（none = 已删除的墓碑）。
//! 名字去重以后放在一个字节池里：编号 → 偏移，偏移处一个字节的长度，后面是名字。
//! 全是 U+00FF 以内的字符（绝大多数文件名）每个字符存一个字节，否则存 UTF-16（偏移的最高位标记）。
//!
//! 搜索分两步：先把每个不重复的名字匹配一遍记进位图，再顺着条目看名字的位、是不是文件夹、在不在范围里。
//! 两步都按 CPU 核数切片并行。命中以后才沿着父下标往上拼出路径。
//!
//! FRN 的低 48 位是 MFT 记录号，高 16 位是序号。USN 日志里的变化按记录号找到条目（“记录号 → 下标”的稠密数组，
//! 记录号不会超过 MFT 的记录总数），比哈希表省内存也快。
//!
//! 每一列分两段：建完时的那一段（可以是映射进来的索引文件，写时复制，见 attach），和之后 USN 日志新加的一段（堆上）。

const std = @import("std");
const search = @import("search.zig");

const Allocator = std.mem.Allocator;

pub const none: u32 = std.math.maxInt(u32);
/// parent 列里表示“父亲是卷的根目录”
pub const at_root: u32 = none - 1;
/// NTFS 根目录固定是 5 号记录
pub const root_record: u64 = 5;
/// 0~15 号记录是元数据文件（$MFT、$LogFile……），11 号 $Extend 下面也都是
const first_user_record: u64 = 16;
const extend_record: u64 = 11;
/// 偏移最高位：名字按 UTF-16 存
const wide_bit: u32 = 1 << 31;
const attr_dir: u32 = 0x10;

pub fn record(frn: u64) u64 {
    return frn & 0x0000_FFFF_FFFF_FFFF;
}

fn seqOf(frn: u64) u32 {
    return @intCast(frn >> 48);
}

fn metaOf(frn: u64, attrs: u32) u32 {
    return seqOf(frn) << 16 | (attrs & 0xFFFF);
}

fn skip(frn: u64, parent_frn: u64, nm_len: usize) bool {
    return record(frn) < first_user_record or record(parent_frn) == extend_record or
        record(frn) >= at_root or nm_len == 0 or nm_len > 255;
}

fn eqlUnaligned(a: []align(1) const u16, b: []align(1) const u16) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| if (x != y) return false;
    return true;
}

fn narrowable(nm: []align(1) const u16) bool {
    for (nm) |c| if (c > 0xFF) return false;
    return true;
}

/// 名字按 UTF-16 码元算的哈希（存成一字节一字符的名字也一样算），去重用。
fn hashName(nm: []align(1) const u16) u32 {
    var h: u64 = 0x9E3779B97F4A7C15 ^ nm.len;
    for (nm) |c| h = (h ^ c) *% 0x100000001B3;
    return @truncate(h ^ (h >> 29));
}

/// 名字写进池子（`pool` 是一列的堆上那一段，或者建索引时的整个池子），返回偏移（含 wide_bit）。
fn appendName(gpa: Allocator, pool: *std.ArrayList(u8), base_len: usize, nm: []align(1) const u16) !u32 {
    const off = base_len + pool.items.len;
    if (off + 1 + nm.len * 2 >= wide_bit) return error.IndexTooLarge;
    const narrow = narrowable(nm);
    const dst = try pool.addManyAsSlice(gpa, 1 + if (narrow) nm.len else nm.len * 2);
    dst[0] = @intCast(nm.len);
    if (narrow) {
        for (dst[1..], nm) |*d, c| d.* = @intCast(c);
        return @intCast(off);
    }
    for (nm, 0..) |c, k| std.mem.writeInt(u16, dst[1 + 2 * k ..][0..2], c, .little);
    return @as(u32, @intCast(off)) | wide_bit;
}

/// 一列：前一段是建完时定下的（可以指向只读映射的文件），后一段是之后新加的（堆上）。
/// 前一段要改的时候按 1024 项一页复制到堆上再改（自己做的写时复制）：
/// 不用系统的写时复制映射，因为那样整个视图都要先算进提交内存（私有内存）。
pub fn Col(comptime T: type) type {
    return struct {
        const Self = @This();
        pub const page_len = 1024;
        base: []const T = &.{},
        /// 前一段里改过的页（下标 / page_len → 那一页的堆上副本）；没改过时是空的
        patched: []?*[page_len]T = &.{},
        tail: std.ArrayList(T) = .empty,

        pub fn deinit(c: *Self, gpa: Allocator, owns_base: bool) void {
            if (owns_base) gpa.free(c.base);
            for (c.patched) |pg| if (pg) |x| gpa.destroy(x);
            gpa.free(c.patched);
            c.tail.deinit(gpa);
            c.* = .{};
        }
        pub fn len(c: *const Self) usize {
            return c.base.len + c.tail.items.len;
        }
        pub fn get(c: *const Self, i: usize) T {
            if (i >= c.base.len) return c.tail.items[i - c.base.len];
            if (c.patched.len != 0) if (c.patched[i / page_len]) |pg| return pg[i % page_len];
            return c.base[i];
        }
        pub fn set(c: *Self, gpa: Allocator, i: usize, v: T) !void {
            if (i >= c.base.len) {
                c.tail.items[i - c.base.len] = v;
                return;
            }
            if (c.patched.len == 0) {
                c.patched = try gpa.alloc(?*[page_len]T, (c.base.len + page_len - 1) / page_len);
                @memset(c.patched, null);
            }
            const p = i / page_len;
            const pg = c.patched[p] orelse blk: {
                const x = try gpa.create([page_len]T);
                const start = p * page_len;
                const n = @min(page_len, c.base.len - start);
                @memcpy(x[0..n], c.base[start..][0..n]);
                c.patched[p] = x;
                break :blk x;
            };
            pg[i % page_len] = v;
        }
        /// 前一段里 `i` 所在的那一页（改过就是副本），返回 [页起点, 页终点) 和内容
        pub fn page(c: *const Self, i: usize) struct { usize, []const T } {
            const p = i / page_len;
            const start = p * page_len;
            const n = @min(page_len, c.base.len - start);
            if (c.patched.len != 0) if (c.patched[p]) |pg| return .{ start, pg[0..n] };
            return .{ start, c.base[start..][0..n] };
        }
        /// [off, off + n) 整段在同一段里（名字是整个追加的，前一段的名字从来不改）
        pub fn run(c: *const Self, off: usize, n: usize) []const T {
            return if (off < c.base.len) c.base[off..][0..n] else c.tail.items[off - c.base.len ..][0..n];
        }
    };
}

/// 名字的长度上限（NTFS 是 255 个 UTF-16 码元），按一字节存的名字要先展开到这样的缓冲区里。
pub const NameBuf = [255]u16;

pub const Index = struct {
    parent: Col(u32) = .{},
    meta: Col(u32) = .{},
    name: Col(u32) = .{},
    /// MFT 记录号 → 下标
    by_record: Col(u32) = .{},
    /// 名字编号 → 池子里的偏移（最高位 = UTF-16）
    name_off: Col(u32) = .{},
    pool: Col(u8) = .{},
    /// 前一段是不是自己从堆上分配的（映射的文件由平台层解除映射）
    owns_base: bool = false,

    pub fn deinit(ix: *Index, gpa: Allocator) void {
        inline for (.{ "parent", "meta", "name", "by_record", "name_off", "pool" }) |f| @field(ix, f).deinit(gpa, ix.owns_base);
        ix.* = .{};
    }

    pub fn len(ix: *const Index) u32 {
        return @intCast(ix.meta.len());
    }

    pub fn attrsOf(ix: *const Index, i: u32) u32 {
        return ix.meta.get(i) & 0xFFFF;
    }

    pub fn isDir(ix: *const Index, i: u32) bool {
        return ix.meta.get(i) & attr_dir != 0;
    }

    /// 墓碑（已删除）
    pub fn dead(ix: *const Index, i: u32) bool {
        return ix.name.get(i) == none;
    }

    /// 编号为 `id` 的名字。一字节一字符存的展开到 `buf` 里。
    pub fn nameById(ix: *const Index, id: u32, buf: *NameBuf) []align(1) const u16 {
        const raw = ix.name_off.get(id);
        const off = raw & ~wide_bit;
        const n = ix.pool.run(off, 1)[0];
        if (raw & wide_bit != 0) {
            const bytes = ix.pool.run(off + 1, @as(usize, n) * 2);
            return @ptrCast(bytes);
        }
        for (buf[0..n], ix.pool.run(off + 1, n)) |*d, c| d.* = c;
        return buf[0..n];
    }

    /// 第 `i` 条的名字（墓碑返回空）。
    pub fn nameOf(ix: *const Index, i: u32, buf: *NameBuf) []align(1) const u16 {
        const id = ix.name.get(i);
        if (id == none) return buf[0..0];
        return ix.nameById(id, buf);
    }

    /// 记录号对应的条目下标（不在索引里返回 null）。
    pub fn indexOfRecord(ix: *const Index, rec: u64) ?u32 {
        if (rec >= ix.by_record.len()) return null;
        const i = ix.by_record.get(@intCast(rec));
        return if (i == none) null else i;
    }

    /// 搜索范围：根目录是 at_root，别的文件夹是它的下标；不在索引里返回 null。
    pub fn scope(ix: *const Index, ancestor_record: u64) ?u32 {
        if (ancestor_record == root_record) return at_root;
        return ix.indexOfRecord(ancestor_record);
    }

    /// 父文件夹的下标；父亲是根目录返回 at_root，孤儿（父目录已删）返回 none。
    pub fn parentOf(ix: *const Index, i: u32) u32 {
        const p = ix.parent.get(i);
        if (p >= at_root) return p;
        if (ix.dead(p)) return none;
        return p;
    }

    /// `i` 是不是在下标为 `anc` 的文件夹里面（任意深度）。at_root 包含一切。
    pub fn isUnderIdx(ix: *const Index, i: u32, anc: u32) bool {
        if (anc == at_root) return true;
        var cur = i;
        var depth: u32 = 0;
        while (depth < 512) : (depth += 1) {
            const p = ix.parentOf(cur);
            if (p == anc) return true;
            if (p >= at_root) return false;
            cur = p;
        }
        return false;
    }

    /// `i` 是不是在记录号为 `ancestor_record` 的文件夹里面（任意深度）。根目录（5）包含一切。
    pub fn isUnder(ix: *const Index, i: u32, ancestor_record: u64) bool {
        const anc = ix.scope(ancestor_record) orelse return false;
        return ix.isUnderIdx(i, anc);
    }

    /// 从根目录起的相对路径（不含盘符和开头的 `\`），写在 `buf` 的末尾，返回那一段。放不下返回 null。
    pub fn relPath(ix: *const Index, buf: []u16, i: u32) ?[]u16 {
        return ix.relPathUnder(buf, i, root_record);
    }

    /// 相对记录号为 `ancestor_record` 的文件夹的路径（同样写在 `buf` 末尾）。`i` 不在它里面返回 null。
    pub fn relPathUnder(ix: *const Index, buf: []u16, i: u32, ancestor_record: u64) ?[]u16 {
        const anc = ix.scope(ancestor_record) orelse return null;
        var end = buf.len;
        var cur = i;
        var first = true;
        var depth: u32 = 0;
        var nb: NameBuf = undefined;
        while (depth < 512) : (depth += 1) {
            if (ix.dead(cur)) return null;
            const n = ix.nameOf(cur, &nb);
            const need = n.len + @intFromBool(!first);
            if (need > end) return null;
            if (!first) {
                end -= 1;
                buf[end] = '\\';
            }
            end -= n.len;
            for (buf[end..][0..n.len], n) |*d, c| d.* = c;
            first = false;
            const p = ix.parentOf(cur);
            if (p == anc) return buf[end..];
            if (p >= at_root) return null; // 到了根目录（范围不是根）或者孤儿
            cur = p;
        }
        return null;
    }

    fn resolveParent(ix: *const Index, parent_frn: u64) u32 {
        const pr = record(parent_frn);
        if (pr == root_record) return at_root;
        const j = ix.indexOfRecord(pr) orelse return none;
        if (ix.meta.get(j) >> 16 != seqOf(parent_frn)) return none;
        return j;
    }

    fn addName(ix: *Index, gpa: Allocator, nm: []align(1) const u16) !u32 {
        const off = try appendName(gpa, &ix.pool.tail, ix.pool.base.len, nm);
        const id: u32 = @intCast(ix.name_off.len());
        if (id >= at_root) return error.IndexTooLarge;
        try ix.name_off.tail.append(gpa, off);
        return id;
    }

    fn setRecord(ix: *Index, gpa: Allocator, r: u64, i: u32) !void {
        while (r >= ix.by_record.len()) try ix.by_record.tail.append(gpa, none);
        try ix.by_record.set(gpa, @intCast(r), i);
    }

    /// 删掉一条（USN 日志里的删除）：留下墓碑，不挪动别的条目。
    pub fn remove(ix: *Index, gpa: Allocator, frn: u64) !void {
        const r = record(frn);
        const i = ix.indexOfRecord(r) orelse return;
        try ix.name.set(gpa, i, none);
        try ix.by_record.set(gpa, @intCast(r), none);
    }

    /// 新建 / 改名 / 移动 / 属性变了：同一个文件（记录号和序号都对得上）就地更新，
    /// 这样文件夹改名以后里面的条目还指着它；记录被重用了（序号变了）就把旧的变成墓碑再加一条。
    pub fn upsert(ix: *Index, gpa: Allocator, frn: u64, parent_frn: u64, attrs: u32, nm: []align(1) const u16) !void {
        if (skip(frn, parent_frn, nm.len)) return;
        const r = record(frn);
        const p = ix.resolveParent(parent_frn);
        const meta = metaOf(frn, attrs);
        if (ix.indexOfRecord(r)) |i| {
            if (ix.meta.get(i) >> 16 == seqOf(frn) and !ix.dead(i)) {
                try ix.meta.set(gpa, i, meta);
                try ix.parent.set(gpa, i, p);
                var nb: NameBuf = undefined;
                const old = ix.nameOf(i, &nb);
                if (!eqlUnaligned(old, nm)) try ix.name.set(gpa, i, try ix.addName(gpa, nm));
                return;
            }
            try ix.name.set(gpa, i, none);
        }
        const i: u32 = @intCast(ix.meta.len());
        if (i >= at_root) return error.IndexTooLarge;
        const id = try ix.addName(gpa, nm);
        try ix.parent.tail.append(gpa, p);
        try ix.meta.tail.append(gpa, meta);
        try ix.name.tail.append(gpa, id);
        try ix.setRecord(gpa, r, i);
    }

    // ------------------------------------------------------------ 存成文件 / 从文件映射

    pub const Header = extern struct {
        magic: [8]u8 = magic,
        version: u32 = file_version,
        volume_serial: u32 = 0,
        journal_id: u64 = 0,
        next_usn: i64 = 0,
        /// 每次写新文件加一（两个槽轮流写，载入时取大的）
        generation: u64 = 0,
        n: u32 = 0,
        records: u32 = 0,
        names: u32 = 0,
        pool_len: u32 = 0,
    };
    pub const magic = "ZFEIDX\x00\x01".*;
    pub const file_version: u32 = 1;

    /// 文件里各列的位置（都按 8 字节对齐，紧跟在文件头后面）。
    pub const Layout = struct {
        parent: usize,
        meta: usize,
        name: usize,
        by_record: usize,
        name_off: usize,
        pool: usize,
        total: usize,

        pub fn of(h: Header) Layout {
            var at: usize = std.mem.alignForward(usize, @sizeOf(Header), 8);
            var l: Layout = undefined;
            l.parent = at;
            at = std.mem.alignForward(usize, at + @as(usize, h.n) * 4, 8);
            l.meta = at;
            at = std.mem.alignForward(usize, at + @as(usize, h.n) * 4, 8);
            l.name = at;
            at = std.mem.alignForward(usize, at + @as(usize, h.n) * 4, 8);
            l.by_record = at;
            at = std.mem.alignForward(usize, at + @as(usize, h.records) * 4, 8);
            l.name_off = at;
            at = std.mem.alignForward(usize, at + @as(usize, h.names) * 4, 8);
            l.pool = at;
            l.total = at + h.pool_len;
            return l;
        }
    };

    /// 存文件用：只存前一段（刚建完时后一段是空的）。返回填好计数的文件头和各段内容。
    pub fn fileParts(ix: *const Index, h: Header) struct { Header, [6][]const u8 } {
        var hh = h;
        hh.n = @intCast(ix.meta.base.len);
        hh.records = @intCast(ix.by_record.base.len);
        hh.names = @intCast(ix.name_off.base.len);
        hh.pool_len = @intCast(ix.pool.base.len);
        return .{ hh, .{
            std.mem.sliceAsBytes(ix.parent.base),
            std.mem.sliceAsBytes(ix.meta.base),
            std.mem.sliceAsBytes(ix.name.base),
            std.mem.sliceAsBytes(ix.by_record.base),
            std.mem.sliceAsBytes(ix.name_off.base),
            ix.pool.base,
        } };
    }

    /// 读文件头，检查魔数、版本和长度。
    pub fn readHeader(bytes: []const u8) ?Header {
        if (bytes.len < @sizeOf(Header)) return null;
        var h: Header = undefined;
        @memcpy(std.mem.asBytes(&h), bytes[0..@sizeOf(Header)]);
        if (!std.mem.eql(u8, &h.magic, &magic) or h.version != file_version) return null;
        if (h.n >= at_root or h.names >= at_root or h.pool_len >= wide_bit) return null;
        if (Layout.of(h).total > bytes.len) return null;
        return h;
    }

    /// 让各列的前一段指向 `bytes`（只读映射进来的文件；要改的页由 Col 复制到堆上）。
    /// `check` 时逐项检查下标和偏移都在范围里（文件可能坏了）；刚自己写出来的文件可以不查，免得把每一页都读一遍。
    pub fn attach(bytes: []align(8) const u8, check: bool) ?Index {
        const h = readHeader(bytes) orelse return null;
        const l = Layout.of(h);
        const u32s = struct {
            fn at(b: []align(8) const u8, off: usize, n: usize) []const u32 {
                return @as([*]const u32, @ptrCast(@alignCast(b[off..].ptr)))[0..n];
            }
        }.at;
        var ix: Index = .{};
        ix.parent.base = u32s(bytes, l.parent, h.n);
        ix.meta.base = u32s(bytes, l.meta, h.n);
        ix.name.base = u32s(bytes, l.name, h.n);
        ix.by_record.base = u32s(bytes, l.by_record, h.records);
        ix.name_off.base = u32s(bytes, l.name_off, h.names);
        ix.pool.base = bytes[l.pool..][0..h.pool_len];
        if (check and !ix.valid()) return null;
        return ix;
    }

    /// 所有下标和偏移都在范围里。
    pub fn valid(ix: *const Index) bool {
        const n = ix.len();
        const names = ix.name_off.len();
        const pool_len = ix.pool.len();
        for (0..n) |k| {
            const i: u32 = @intCast(k);
            const p = ix.parent.get(i);
            if (p < at_root and p >= n) return false;
            const id = ix.name.get(i);
            if (id != none and id >= names) return false;
        }
        for (0..ix.by_record.len()) |r| {
            const i = ix.by_record.get(r);
            if (i != none and i >= n) return false;
        }
        for (0..names) |k| {
            const raw = ix.name_off.get(k);
            const off = raw & ~wide_bit;
            if (off >= pool_len) return false;
            // 一个名字不会跨两段（整个追加的），所以只查前一段里的
            const in_base = off < ix.pool.base.len;
            const limit = if (in_base) ix.pool.base.len else pool_len;
            const nlen: usize = ix.pool.run(off, 1)[0];
            if (nlen == 0) return false;
            if (off + 1 + nlen * @as(usize, if (raw & wide_bit != 0) 2 else 1) > limit) return false;
        }
        return true;
    }
};

/// 建索引：先一条条加，最后 finish 解析父下标、交出紧凑的 Index。名字在这里去重。
pub const Builder = struct {
    /// 先存父亲的记录号，finish 时就地换成下标
    parent: std.ArrayList(u32) = .empty,
    parent_seq: std.ArrayList(u16) = .empty,
    meta: std.ArrayList(u32) = .empty,
    name: std.ArrayList(u32) = .empty,
    by_record: std.ArrayList(u32) = .empty,
    name_off: std.ArrayList(u32) = .empty,
    name_hash: std.ArrayList(u32) = .empty,
    pool: std.ArrayList(u8) = .empty,
    dedup: std.HashMapUnmanaged(u32, void, Ctx, 80) = .empty,

    const Ctx = struct {
        b: *const Builder,
        pub fn hash(c: Ctx, id: u32) u64 {
            return c.b.name_hash.items[id];
        }
        pub fn eql(_: Ctx, a: u32, b: u32) bool {
            return a == b;
        }
    };
    const Adapter = struct {
        b: *const Builder,
        h: u32,
        pub fn hash(a: Adapter, _: []align(1) const u16) u64 {
            return a.h;
        }
        pub fn eql(a: Adapter, nm: []align(1) const u16, id: u32) bool {
            if (a.b.name_hash.items[id] != a.h) return false;
            const raw = a.b.name_off.items[id];
            const off = raw & ~wide_bit;
            const p = a.b.pool.items;
            if (p[off] != nm.len) return false;
            if (raw & wide_bit != 0) {
                for (nm, 0..) |c, k| if (std.mem.readInt(u16, p[off + 1 + 2 * k ..][0..2], .little) != c) return false;
            } else {
                for (nm, p[off + 1 ..][0..nm.len]) |c, d| if (c != d) return false;
            }
            return true;
        }
    };

    pub fn deinit(b: *Builder, gpa: Allocator) void {
        b.parent.deinit(gpa);
        b.parent_seq.deinit(gpa);
        b.meta.deinit(gpa);
        b.name.deinit(gpa);
        b.by_record.deinit(gpa);
        b.name_off.deinit(gpa);
        b.name_hash.deinit(gpa);
        b.pool.deinit(gpa);
        b.dedup.deinit(gpa);
        b.* = .{};
    }

    pub fn len(b: *const Builder) u32 {
        return @intCast(b.meta.items.len);
    }

    /// 加一条。元数据文件直接跳过。名字可以不对齐（直接指向 FSCTL 输出缓冲区）。
    pub fn add(b: *Builder, gpa: Allocator, frn: u64, parent_frn: u64, attrs: u32, nm: []align(1) const u16) !void {
        if (skip(frn, parent_frn, nm.len)) return;
        const i: u32 = @intCast(b.meta.items.len);
        if (i >= at_root) return error.IndexTooLarge;
        const h = hashName(nm);
        const gop = try b.dedup.getOrPutContextAdapted(gpa, nm, Adapter{ .b = b, .h = h }, Ctx{ .b = b });
        if (!gop.found_existing) {
            const id: u32 = @intCast(b.name_off.items.len);
            if (id >= at_root) return error.IndexTooLarge;
            // 先占位（哈希表里已经放了 id），再写名字
            try b.name_hash.append(gpa, h);
            errdefer _ = b.name_hash.pop();
            try b.name_off.append(gpa, try appendName(gpa, &b.pool, 0, nm));
            gop.key_ptr.* = id;
        }
        const pr = record(parent_frn);
        try b.parent.append(gpa, if (pr >= at_root) none else @intCast(pr));
        try b.parent_seq.append(gpa, @intCast(seqOf(parent_frn)));
        try b.meta.append(gpa, metaOf(frn, attrs));
        try b.name.append(gpa, gop.key_ptr.*);
        const r: usize = @intCast(record(frn));
        if (r >= b.by_record.items.len) {
            const old = b.by_record.items.len;
            try b.by_record.resize(gpa, r + 1);
            @memset(b.by_record.items[old..], none);
        }
        // 同一个记录出现两次（不应该）：后来的算数，先前的变墓碑
        const prev = b.by_record.items[r];
        if (prev != none) b.name.items[prev] = none;
        b.by_record.items[r] = i;
    }

    /// 解析父下标，收紧内存，交出索引。之后 Builder 是空的。
    pub fn finish(b: *Builder, gpa: Allocator) !Index {
        b.dedup.deinit(gpa);
        b.dedup = .empty;
        b.name_hash.clearAndFree(gpa);
        if (b.by_record.items.len <= root_record) {
            const old = b.by_record.items.len;
            try b.by_record.resize(gpa, root_record + 1);
            @memset(b.by_record.items[old..], none);
        }
        const recs = b.by_record.items;
        for (b.parent.items, b.parent_seq.items) |*p, sq| {
            const pr = p.*;
            p.* = blk: {
                if (pr == root_record) break :blk at_root;
                if (pr >= recs.len) break :blk none;
                const j = recs[pr];
                if (j == none or b.meta.items[j] >> 16 != sq) break :blk none;
                break :blk j;
            };
        }
        b.parent_seq.clearAndFree(gpa);
        var ix: Index = .{ .owns_base = true };
        errdefer ix.deinit(gpa);
        ix.parent.base = try b.parent.toOwnedSlice(gpa);
        ix.meta.base = try b.meta.toOwnedSlice(gpa);
        ix.name.base = try b.name.toOwnedSlice(gpa);
        ix.by_record.base = try b.by_record.toOwnedSlice(gpa);
        ix.name_off.base = try b.name_off.toOwnedSlice(gpa);
        ix.pool.base = try b.pool.toOwnedSlice(gpa);
        b.deinit(gpa);
        return ix;
    }
};

/// 多线程搜索整个索引，结果按下标排好（和单线程顺序一致）。`threads` 为 0 时按 CPU 核数。
/// `under` 是范围文件夹的记录号（根目录 = 整卷）；不在索引里返回空。
pub fn searchParallel(ix: *const Index, gpa: Allocator, m: *const search.Matcher, under: u64, limit: usize, threads: usize) ![]u32 {
    const anc = ix.scope(under) orelse return gpa.alloc(u32, 0);
    const n_cpu = if (threads != 0) threads else std.Thread.getCpuCount() catch 4;
    const n: usize = @max(1, @min(n_cpu, 64));

    // 第一步：每个不重复的名字匹配一次
    const names = ix.name_off.len();
    const bits = try gpa.alloc(u64, (names + 63) / 64);
    defer gpa.free(bits);
    {
        const words = bits.len;
        const per = (words + n - 1) / n;
        const P1 = struct {
            fn run(ix_: *const Index, m_: *const search.Matcher, bits_: []u64, w0: usize, w1: usize, total: usize) void {
                var nb: NameBuf = undefined;
                for (w0..w1) |w| {
                    var word: u64 = 0;
                    const lo = w * 64;
                    const hi = @min(total, lo + 64);
                    for (lo..hi) |id| {
                        const nm = ix_.nameById(@intCast(id), &nb);
                        if (m_.filter.okNameText(nm) and m_.matches(nm)) word |= @as(u64, 1) << @intCast(id - lo);
                    }
                    bits_[w] = word;
                }
            }
        };
        var handles: [64]?std.Thread = @splat(null);
        for (1..n) |k| {
            const w0 = @min(words, k * per);
            const w1 = @min(words, (k + 1) * per);
            if (w0 == w1) continue;
            handles[k] = std.Thread.spawn(.{}, P1.run, .{ ix, m, bits, w0, w1, names }) catch null;
            if (handles[k] == null) P1.run(ix, m, bits, w0, w1, names);
        }
        P1.run(ix, m, bits, 0, @min(words, per), names);
        for (handles[0..n]) |h| if (h) |th| th.join();
    }

    // 第二步：顺着条目看名字的位、文件夹条件和范围
    const total = ix.len();
    const Part = struct {
        out: std.ArrayList(u32) = .empty,
        err: ?anyerror = null,
        fn run(p: *@This(), ix_: *const Index, gpa_: Allocator, m_: *const search.Matcher, bits_: []const u64, anc_: u32, s: u32, e: u32, lim: usize) void {
            p.scan(ix_, gpa_, m_, bits_, anc_, s, e, lim) catch |err| {
                p.err = err;
            };
        }
        fn scan(p: *@This(), ix_: *const Index, gpa_: Allocator, m_: *const search.Matcher, bits_: []const u64, anc_: u32, s: u32, e: u32, lim: usize) !void {
            // 前一段按页扫（改过的页用副本），后一段整段扫；内层循环里不用判断在哪
            const nb: u32 = @intCast(ix_.name.base.len);
            var i = s;
            while (i < @min(e, nb)) {
                const start, const ids = ix_.name.page(i);
                _, const metas = ix_.meta.page(i);
                const lo = i - start;
                const hi = @min(ids.len, e - start);
                try p.scanSlice(ix_, gpa_, m_, bits_, anc_, i, ids[lo..hi], metas[lo..hi], lim);
                i = @intCast(start + hi);
            }
            if (i < e) try p.scanSlice(ix_, gpa_, m_, bits_, anc_, i, ix_.name.tail.items[i - nb .. e - nb], ix_.meta.tail.items[i - nb .. e - nb], lim);
        }
        fn scanSlice(p: *@This(), ix_: *const Index, gpa_: Allocator, m_: *const search.Matcher, bits_: []const u64, anc_: u32, first: u32, ids: []const u32, metas: []const u32, lim: usize) !void {
            if (p.out.items.len >= lim) return;
            for (ids, metas, 0..) |id, meta, k| {
                if (id == none) continue;
                if (bits_[id >> 6] & (@as(u64, 1) << @intCast(id & 63)) == 0) continue;
                if (!m_.filter.okDir(meta & attr_dir != 0)) continue;
                const i: u32 = first + @as(u32, @intCast(k));
                if (!ix_.isUnderIdx(i, anc_)) continue;
                try p.out.append(gpa_, i);
                if (p.out.items.len >= lim) return;
            }
        }
    };
    var parts: [64]Part = @splat(.{});
    defer for (parts[0..n]) |*p| p.out.deinit(gpa);
    var handles: [64]?std.Thread = @splat(null);
    const chunk: u32 = @intCast((total + n - 1) / n);
    for (1..n) |k| {
        const s: u32 = @intCast(@min(total, k * chunk));
        const e: u32 = @intCast(@min(total, (k + 1) * chunk));
        if (s == e) continue;
        handles[k] = std.Thread.spawn(.{}, Part.run, .{ &parts[k], ix, gpa, m, bits, anc, s, e, limit }) catch null;
        if (handles[k] == null) Part.run(&parts[k], ix, gpa, m, bits, anc, s, e, limit);
    }
    Part.run(&parts[0], ix, gpa, m, bits, anc, 0, @min(total, chunk), limit);
    for (handles[0..n]) |h| if (h) |th| th.join();
    var count: usize = 0;
    for (parts[0..n]) |*p| {
        if (p.err) |e| return e;
        count += p.out.items.len;
    }
    const out = try gpa.alloc(u32, @min(count, limit));
    var w: usize = 0;
    for (parts[0..n]) |*p| {
        const k = @min(p.out.items.len, out.len - w);
        @memcpy(out[w..][0..k], p.out.items[0..k]);
        w += k;
    }
    return out;
}

const t = std.testing;
const L = std.unicode.utf8ToUtf16LeStringLiteral;

fn find(ix: *const Index, q: []const u16, under: u64) ![]u32 {
    var m = (try search.Matcher.init(t.allocator, q)).?;
    defer m.deinit(t.allocator);
    return searchParallel(ix, t.allocator, &m, under, 100000, 1);
}

test "paths, ancestry, search" {
    var b: Builder = .{};
    defer b.deinit(t.allocator);
    const seq: u64 = 1 << 48;
    // 根(5) ─ Users(30) ─ me(31) ─ notes.txt(40)
    //       └ Windows(32) ─ notepad.exe(41)
    // 孩子先于父亲出现（MFT 按记录号顺序，不一定父亲在前）
    try b.add(t.allocator, 40 | seq, 31 | seq, 0x20, L("notes.txt"));
    try b.add(t.allocator, 3, 5, 0, L("$Volume")); // 元数据，跳过
    try b.add(t.allocator, 30 | seq, 5 | seq, 0x10, L("Users"));
    try b.add(t.allocator, 31 | seq, 30 | seq, 0x10, L("me"));
    try b.add(t.allocator, 32 | seq, 5 | seq, 0x10, L("Windows"));
    try b.add(t.allocator, 41 | seq, 32 | seq, 0x20, L("notepad.exe"));
    // 父记录被重用过（序号对不上）：孤儿
    try b.add(t.allocator, 42 | seq, 31 | (2 << 48), 0x20, L("orphan.txt"));
    // 中文名（按 UTF-16 存）和重名（去重）
    try b.add(t.allocator, 43 | seq, 31 | seq, 0x20, L("报告.txt"));
    try b.add(t.allocator, 44 | seq, 32 | seq, 0x20, L("notes.txt"));
    var ix = try b.finish(t.allocator);
    defer ix.deinit(t.allocator);
    try t.expectEqual(@as(u32, 8), ix.len());
    try t.expectEqual(@as(usize, 7), ix.name_off.len()); // notes.txt 只存一次

    var buf: [64]u16 = undefined;
    try t.expectEqualSlices(u16, L("Users\\me\\notes.txt"), ix.relPath(&buf, 0).?);
    try t.expectEqualSlices(u16, L("Windows"), ix.relPath(&buf, 3).?);
    try t.expectEqualSlices(u16, L("Users\\me\\报告.txt"), ix.relPath(&buf, 6).?);
    try t.expectEqualSlices(u16, L("Windows\\notes.txt"), ix.relPath(&buf, 7).?);
    try t.expect(ix.relPath(&buf, 5) == null);
    try t.expect(ix.relPath(buf[0..5], 0) == null);

    try t.expectEqualSlices(u16, L("me\\notes.txt"), ix.relPathUnder(&buf, 0, 30).?);
    try t.expect(ix.relPathUnder(&buf, 4, 30) == null);
    try t.expect(ix.isUnder(0, 30));
    try t.expect(!ix.isUnder(0, 32));
    try t.expect(ix.isUnder(4, root_record));

    const a = try find(&ix, L("note"), root_record);
    defer t.allocator.free(a);
    try t.expectEqualSlices(u32, &.{ 0, 4, 7 }, a);
    const c = try find(&ix, L("note"), 30);
    defer t.allocator.free(c);
    try t.expectEqualSlices(u32, &.{0}, c);
    const d = try find(&ix, L("报告"), root_record);
    defer t.allocator.free(d);
    try t.expectEqualSlices(u32, &.{6}, d);
    // 只要文件夹
    const e = try find(&ix, L("kind:folder"), root_record);
    defer t.allocator.free(e);
    try t.expectEqualSlices(u32, &.{ 1, 2, 3 }, e);
}

test "parallel search matches single-threaded" {
    var b: Builder = .{};
    defer b.deinit(t.allocator);
    var nb: [32]u8 = undefined;
    var wb: [32]u16 = undefined;
    for (0..1000) |k| {
        const s = try std.fmt.bufPrint(&nb, "file{d}.{s}", .{ k % 400, if (k % 3 == 0) "txt" else "dat" });
        const w = try std.unicode.utf8ToUtf16Le(&wb, s);
        try b.add(t.allocator, 100 + k, root_record, 0x20, wb[0..w]);
    }
    var ix = try b.finish(t.allocator);
    defer ix.deinit(t.allocator);
    var m = (try search.Matcher.init(t.allocator, L("*.txt"))).?;
    defer m.deinit(t.allocator);
    const a = try searchParallel(&ix, t.allocator, &m, root_record, 100000, 1);
    defer t.allocator.free(a);
    const c = try searchParallel(&ix, t.allocator, &m, root_record, 100000, 7);
    defer t.allocator.free(c);
    try t.expectEqual(@as(usize, 334), a.len);
    try t.expectEqualSlices(u32, a, c);
    const lim = try searchParallel(&ix, t.allocator, &m, root_record, 10, 7);
    defer t.allocator.free(lim);
    try t.expectEqualSlices(u32, a[0..10], lim);
}

test "remove and upsert" {
    var b: Builder = .{};
    defer b.deinit(t.allocator);
    try b.add(t.allocator, 30, root_record, 0x10, L("dir"));
    try b.add(t.allocator, 40, 30, 0x20, L("a.txt"));
    try b.add(t.allocator, 41, 30, 0x10, L("sub"));
    try b.add(t.allocator, 50, 41, 0x20, L("deep.txt"));
    var ix = try b.finish(t.allocator);
    defer ix.deinit(t.allocator);

    try ix.remove(t.allocator, 40);
    {
        const r = try find(&ix, L("a.txt"), root_record);
        defer t.allocator.free(r);
        try t.expectEqual(@as(usize, 0), r.len);
    }

    // 新记录号超出原来的反查表：要扩容
    try ix.upsert(t.allocator, 5000, 30, 0x20, L("b.txt"));
    try ix.upsert(t.allocator, 5000, 30, 0x20, L("b.txt")); // 重复的不再加
    try t.expectEqual(@as(u32, 5), ix.len());
    // 改名：就地替换
    try ix.upsert(t.allocator, 5000, 30, 0x20, L("c.txt"));
    try t.expectEqual(@as(u32, 5), ix.len());
    var buf: [32]u16 = undefined;
    {
        const r = try find(&ix, L("*.txt"), 30);
        defer t.allocator.free(r);
        try t.expectEqual(@as(usize, 2), r.len);
        try t.expectEqualSlices(u16, L("dir\\sub\\deep.txt"), ix.relPath(&buf, r[0]).?);
        try t.expectEqualSlices(u16, L("dir\\c.txt"), ix.relPath(&buf, r[1]).?);
    }
    // 文件夹改名：里面的条目跟着变
    try ix.upsert(t.allocator, 41, 30, 0x10, L("renamed"));
    try t.expectEqualSlices(u16, L("dir\\renamed\\deep.txt"), ix.relPath(&buf, 3).?);
    // 文件夹移到根目录下
    try ix.upsert(t.allocator, 41, root_record, 0x10, L("renamed"));
    try t.expectEqualSlices(u16, L("renamed\\deep.txt"), ix.relPath(&buf, 3).?);
    try t.expect(!ix.isUnder(3, 30));
    // 记录被重用（序号变了）：旧的变墓碑，孩子成了孤儿
    try ix.upsert(t.allocator, 41 | (1 << 48), 30, 0x20, L("new.bin"));
    try t.expect(ix.dead(2));
    try t.expect(ix.relPath(&buf, 3) == null);
    try t.expectEqualSlices(u16, L("dir\\new.bin"), ix.relPath(&buf, ix.len() - 1).?);
}

test "file round trip" {
    var b: Builder = .{};
    defer b.deinit(t.allocator);
    try b.add(t.allocator, 30, root_record, 0x10, L("dir"));
    try b.add(t.allocator, 40, 30, 0x20, L("a.txt"));
    try b.add(t.allocator, 41, 30, 0x20, L("名字.txt"));
    var ix = try b.finish(t.allocator);
    defer ix.deinit(t.allocator);

    const hdr, const parts = ix.fileParts(.{ .volume_serial = 7, .journal_id = 9, .next_usn = 1234 });
    const l = Index.Layout.of(hdr);
    const bytes = try t.allocator.alignedAlloc(u8, .@"8", l.total);
    defer t.allocator.free(bytes);
    @memset(bytes, 0);
    @memcpy(bytes[0..@sizeOf(Index.Header)], std.mem.asBytes(&hdr));
    const offs = [6]usize{ l.parent, l.meta, l.name, l.by_record, l.name_off, l.pool };
    for (parts, offs) |p, o| @memcpy(bytes[o..][0..p.len], p);

    var m = Index.attach(bytes, true).?;
    // 前一段只读也能改（按页复制到堆上）
    defer m.deinit(t.allocator); // 前一段不归它管，只释放后一段
    try t.expectEqual(@as(u32, 3), m.len());
    var buf: [32]u16 = undefined;
    try t.expectEqualSlices(u16, L("dir\\名字.txt"), m.relPath(&buf, 2).?);
    try m.upsert(t.allocator, 40, 30, 0x20, L("b.txt"));
    try t.expectEqualSlices(u16, L("dir\\b.txt"), m.relPath(&buf, 1).?);
    try m.upsert(t.allocator, 60, 30, 0x20, L("tail.txt"));
    try t.expectEqualSlices(u16, L("dir\\tail.txt"), m.relPath(&buf, 3).?);
    try t.expect(m.valid());

    // 坏文件：越界的父下标
    bytes[l.parent] = 200;
    try t.expect(Index.attach(bytes, true) == null);
    // 魔数不对
    bytes[0] = 'X';
    try t.expect(Index.readHeader(bytes) == null);
}

test "patched pages of a read-only base" {
    var b: Builder = .{};
    defer b.deinit(t.allocator);
    var nb: [32]u8 = undefined;
    var wb: [32]u16 = undefined;
    for (0..3000) |k| {
        const s = try std.fmt.bufPrint(&nb, "f{d}.{s}", .{ k, if (k % 2 == 0) "txt" else "dat" });
        const w = try std.unicode.utf8ToUtf16Le(&wb, s);
        try b.add(t.allocator, 100 + k, root_record, 0x20, wb[0..w]);
    }
    var ix = try b.finish(t.allocator);
    defer ix.deinit(t.allocator);
    const hdr, const parts = ix.fileParts(.{});
    const l = Index.Layout.of(hdr);
    const bytes = try t.allocator.alignedAlloc(u8, .@"8", l.total);
    defer t.allocator.free(bytes);
    @memset(bytes, 0);
    @memcpy(bytes[0..@sizeOf(Index.Header)], std.mem.asBytes(&hdr));
    const offs = [6]usize{ l.parent, l.meta, l.name, l.by_record, l.name_off, l.pool };
    for (parts, offs) |p, o| @memcpy(bytes[o..][0..p.len], p);
    const snapshot = try t.allocator.dupe(u8, bytes);
    defer t.allocator.free(snapshot);

    var m = Index.attach(bytes, true).?;
    defer m.deinit(t.allocator);
    // 删掉第 0、1500、2998 条（三个不同的页），改一条的名字
    try m.remove(t.allocator, 100);
    try m.remove(t.allocator, 1600);
    try m.remove(t.allocator, 3098);
    try m.upsert(t.allocator, 102, root_record, 0x20, L("renamed.dat"));
    try t.expect(std.mem.eql(u8, bytes, snapshot)); // 映射的那段一个字节都没动
    var q = (try search.Matcher.init(t.allocator, L("*.txt"))).?;
    defer q.deinit(t.allocator);
    for ([_]usize{ 1, 3, 8 }) |threads| {
        const r = try searchParallel(&m, t.allocator, &q, root_record, 100000, threads);
        defer t.allocator.free(r);
        try t.expectEqual(@as(usize, 1500 - 4), r.len);
        for (r) |i| try t.expect(i % 2 == 0 and i != 0 and i != 1500 and i != 2998 and i != 2);
    }
}
