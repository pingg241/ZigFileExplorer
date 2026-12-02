//! 7z 压缩包：读头、列文件、把“文件夹”（7z 的解压单元，固实压缩时一个文件夹装很多文件）整个解到内存。
//!
//! 格式按 7-Zip 自带的 DOC/7zFormat.txt；规范没写清楚的地方（子流的大小和 CRC 怎么对应、
//! 哪个编码器是主输出、空流 / 空文件位）照 LZMA SDK 的 C/7zArcIn.c（SzReadHeader2、ReadUnpackInfo、
//! ReadSubStreamsInfo）的做法。
//!
//! 支持的方法：Copy、LZMA、LZMA2（core/lzma.zig）、Deflate（std.compress.flate）、
//! BCJ x86 过滤器（照 C/Bra86.c 移植）、Delta。加密（7zAES）、BCJ2、PPMd、BZip2 报 Unsupported。
//! 每个编码器只能一进一出（7-Zip 默认的 LZMA2、LZMA2 + BCJ、LZMA + BCJ 都是）。

const std = @import("std");
const crc32 = @import("crc32.zig");
const lzma = @import("lzma.zig");

pub const signature = [6]u8{ '7', 'z', 0xBC, 0xAF, 0x27, 0x1C };

pub fn detect(bytes: []const u8) bool {
    return bytes.len >= 32 and std.mem.eql(u8, bytes[0..6], &signature);
}

pub const Error = error{ BadArchive, Unsupported, Encrypted, TooBig, OutOfMemory };

const id = struct {
    const end = 0x00;
    const header = 0x01;
    const archive_properties = 0x02;
    const additional_streams = 0x03;
    const main_streams = 0x04;
    const files_info = 0x05;
    const pack_info = 0x06;
    const unpack_info = 0x07;
    const substreams_info = 0x08;
    const size = 0x09;
    const crc = 0x0A;
    const folder = 0x0B;
    const coders_unpack_size = 0x0C;
    const num_unpack_stream = 0x0D;
    const empty_stream = 0x0E;
    const empty_file = 0x0F;
    const anti = 0x10;
    const name = 0x11;
    const mtime = 0x14;
    const win_attributes = 0x15;
    const encoded_header = 0x17;
};

pub const method = struct {
    pub const copy: u64 = 0x00;
    pub const delta: u64 = 0x03;
    pub const bcj_x86: u64 = 0x04;
    pub const arm64: u64 = 0x0A;
    pub const lzma2: u64 = 0x21;
    pub const lzma1: u64 = 0x030101;
    pub const bcj_7z: u64 = 0x03030103;
    pub const bcj2: u64 = 0x0303011B;
    pub const deflate: u64 = 0x040108;
    pub const aes: u64 = 0x06F10701;
};

pub const Coder = struct {
    method: u64,
    props: []const u8,
    num_in: u32,
};

pub const Folder = struct {
    coders: []Coder,
    /// 编码器输入流 `[0]` 接编码器 `[1]` 的输出
    bonds: [][2]u32,
    /// 来自打包流的输入流编号（输入流按编码器顺序编号）
    packed_streams: []u32,
    /// 第一个打包流在 `Db.packs` 里的下标
    first_pack: u32,
    /// 每个编码器的输出大小
    unpack_sizes: []u64,
    /// 主输出（没被别的编码器接走的那个编码器）
    main: u32,
    crc: ?u32,

    pub fn unpackSize(f: Folder) u64 {
        return f.unpack_sizes[f.main];
    }
};

pub const Pack = struct { off: u64, size: u64 };

pub const File = struct {
    /// UTF-16（7z 里的原样，`/` 或 `\` 都可能出现，由调用方规范化）
    name: []const u16,
    dir: bool,
    size: u64,
    /// 所在文件夹；空文件和文件夹是 null
    folder: ?u32,
    /// 在文件夹解开后的数据里的偏移
    off: u64,
    crc: ?u32,
    /// FILETIME，0 = 没有
    mtime: u64,
    /// Windows 文件属性（null = 没有记）
    attrs: ?u32,
};

pub const Db = struct {
    arena: std.heap.ArenaAllocator,
    packs: []Pack,
    folders: []Folder,
    files: []File,

    pub fn deinit(db: *Db) void {
        db.arena.deinit();
    }
};

const Reader = struct {
    d: []const u8,
    i: usize = 0,

    fn byte(r: *Reader) Error!u8 {
        if (r.i >= r.d.len) return error.BadArchive;
        r.i += 1;
        return r.d[r.i - 1];
    }

    fn bytes(r: *Reader, n: u64) Error![]const u8 {
        if (n > r.d.len - r.i) return error.BadArchive;
        const s = r.d[r.i..][0..@intCast(n)];
        r.i += @intCast(n);
        return s;
    }

    /// 7z 的变长 UINT64：第一个字节开头有几个 1，后面就跟几个字节（小端），剩下的位是最高位。
    fn number(r: *Reader) Error!u64 {
        const first = try r.byte();
        var mask: u8 = 0x80;
        var v: u64 = 0;
        var i: u6 = 0;
        while (i < 8) : (i += 1) {
            if (first & mask == 0) {
                const high: u64 = first & (mask -% 1);
                return v | (high << (i * 8));
            }
            v |= @as(u64, try r.byte()) << (i * 8);
            mask >>= 1;
        }
        return v;
    }

    fn num32(r: *Reader) Error!u32 {
        const v = try r.number();
        if (v > std.math.maxInt(u32)) return error.Unsupported;
        return @intCast(v);
    }

    fn u32le(r: *Reader) Error!u32 {
        return std.mem.readInt(u32, (try r.bytes(4))[0..4], .little);
    }

    fn u64le(r: *Reader) Error!u64 {
        return std.mem.readInt(u64, (try r.bytes(8))[0..8], .little);
    }

    fn skipData(r: *Reader) Error!void {
        _ = try r.bytes(try r.number());
    }

    /// 位向量（高位在前）
    fn bits(r: *Reader, a: std.mem.Allocator, n: usize) Error![]bool {
        const out = try a.alloc(bool, n);
        var cur: u8 = 0;
        for (out, 0..) |*b, k| {
            if (k % 8 == 0) cur = try r.byte();
            b.* = cur & (@as(u8, 0x80) >> @intCast(k % 8)) != 0;
        }
        return out;
    }

    /// 先一个“全都有”字节，不是的话再跟位向量
    fn defined(r: *Reader, a: std.mem.Allocator, n: usize) Error![]bool {
        if (try r.byte() != 0) {
            const out = try a.alloc(bool, n);
            @memset(out, true);
            return out;
        }
        return r.bits(a, n);
    }

    fn expect(r: *Reader, v: u8) Error!void {
        if (try r.byte() != v) return error.BadArchive;
    }
};

const Streams = struct {
    packs: []Pack = &.{},
    folders: []Folder = &.{},
    /// 每个文件夹有几个子流（文件）
    num_sub: []u32 = &.{},
    sub_sizes: []u64 = &.{},
    sub_crcs: []?u32 = &.{},
};

fn readDigests(r: *Reader, a: std.mem.Allocator, n: usize) Error![]?u32 {
    const def = try r.defined(a, n);
    const out = try a.alloc(?u32, n);
    for (out, def) |*o, d| o.* = if (d) try r.u32le() else null;
    return out;
}

fn readFolder(r: *Reader, a: std.mem.Allocator) Error!Folder {
    const n_coders = try r.num32();
    if (n_coders == 0 or n_coders > 64) return error.Unsupported;
    const coders = try a.alloc(Coder, n_coders);
    var n_in: u32 = 0;
    for (coders) |*c| {
        const main_byte = try r.byte();
        if (main_byte & 0xC0 != 0) return error.Unsupported;
        const id_len = main_byte & 0x0F;
        if (id_len > 8) return error.Unsupported;
        var m: u64 = 0;
        for (try r.bytes(id_len)) |b| m = (m << 8) | b;
        var ins: u32 = 1;
        if (main_byte & 0x10 != 0) {
            ins = try r.num32();
            const outs = try r.num32();
            if (outs != 1 or ins == 0 or ins > 64) return error.Unsupported;
        }
        const props: []const u8 = if (main_byte & 0x20 != 0) try r.bytes(try r.number()) else &.{};
        c.* = .{ .method = m, .props = props, .num_in = ins };
        n_in += ins;
    }
    const n_bonds = n_coders - 1;
    if (n_in < n_bonds or n_in > 64) return error.BadArchive;
    const bonds = try a.alloc([2]u32, n_bonds);
    var in_used: [64]bool = @splat(false);
    var coder_used: [64]bool = @splat(false);
    for (bonds) |*b| {
        b[0] = try r.num32();
        b[1] = try r.num32();
        if (b[0] >= n_in or in_used[b[0]] or b[1] >= n_coders or coder_used[b[1]]) return error.BadArchive;
        in_used[b[0]] = true;
        coder_used[b[1]] = true;
    }
    const n_packed = n_in - n_bonds;
    const packed_streams = try a.alloc(u32, n_packed);
    if (n_packed == 1) {
        packed_streams[0] = for (0..n_in) |k| {
            if (!in_used[k]) break @intCast(k);
        } else return error.BadArchive;
    } else for (packed_streams) |*p| {
        p.* = try r.num32();
        if (p.* >= n_in or in_used[p.*]) return error.BadArchive;
        in_used[p.*] = true;
    }
    const main: u32 = for (0..n_coders) |k| {
        if (!coder_used[k]) break @intCast(k);
    } else return error.BadArchive;
    return .{ .coders = coders, .bonds = bonds, .packed_streams = packed_streams, .first_pack = 0, .unpack_sizes = &.{}, .main = main, .crc = null };
}

fn readStreams(r: *Reader, a: std.mem.Allocator) Error!Streams {
    var s: Streams = .{};
    var t = try r.byte();
    if (t == id.pack_info) {
        const pack_pos = try r.number();
        const n = try r.num32();
        s.packs = try a.alloc(Pack, n);
        @memset(s.packs, .{ .off = 0, .size = 0 });
        while (true) {
            const k = try r.byte();
            if (k == id.end) break;
            if (k == id.size) {
                var off = pack_pos;
                for (s.packs) |*p| {
                    p.* = .{ .off = off, .size = try r.number() };
                    off +%= p.size;
                }
            } else if (k == id.crc) {
                _ = try readDigests(r, a, n);
            } else try r.skipData();
        }
        t = try r.byte();
    }
    if (t == id.unpack_info) {
        try r.expect(id.folder);
        const n = try r.num32();
        if (try r.byte() != 0) return error.Unsupported; // External
        s.folders = try a.alloc(Folder, n);
        var first_pack: u32 = 0;
        for (s.folders) |*f| {
            f.* = try readFolder(r, a);
            f.first_pack = first_pack;
            first_pack += @intCast(f.packed_streams.len);
            if (first_pack > s.packs.len) return error.BadArchive;
        }
        try r.expect(id.coders_unpack_size);
        for (s.folders) |*f| {
            f.unpack_sizes = try a.alloc(u64, f.coders.len);
            for (f.unpack_sizes) |*u| u.* = try r.number();
        }
        while (true) {
            const k = try r.byte();
            if (k == id.end) break;
            if (k == id.crc) {
                const crcs = try readDigests(r, a, n);
                for (s.folders, crcs) |*f, c| f.crc = c;
            } else try r.skipData();
        }
        t = try r.byte();
    }
    // 子流：默认每个文件夹一个文件
    s.num_sub = try a.alloc(u32, s.folders.len);
    @memset(s.num_sub, 1);
    if (t == id.substreams_info) {
        var k = try r.byte();
        if (k == id.num_unpack_stream) {
            for (s.num_sub) |*ns| ns.* = try r.num32();
            k = try r.byte();
        }
        var total: usize = 0;
        for (s.num_sub) |ns| total += ns;
        s.sub_sizes = try a.alloc(u64, total);
        var j: usize = 0;
        for (s.folders, s.num_sub) |f, ns| {
            if (ns == 0) continue;
            var sum: u64 = 0;
            for (0..ns - 1) |_| {
                if (k != id.size) return error.BadArchive;
                const v = try r.number();
                s.sub_sizes[j] = v;
                sum +%= v;
                j += 1;
            }
            if (sum > f.unpackSize()) return error.BadArchive;
            s.sub_sizes[j] = f.unpackSize() - sum;
            j += 1;
        }
        if (k == id.size) k = try r.byte();
        // CRC：只有一个子流、文件夹自己有 CRC 的，就用文件夹的；其余的按顺序从这里取
        s.sub_crcs = try a.alloc(?u32, total);
        @memset(s.sub_crcs, null);
        var n_unknown: usize = 0;
        for (s.folders, s.num_sub) |f, ns| {
            if (ns != 1 or f.crc == null) n_unknown += ns;
        }
        while (k != id.end) : (k = try r.byte()) {
            if (k != id.crc) {
                try r.skipData();
                continue;
            }
            const digests = try readDigests(r, a, n_unknown);
            var di: usize = 0;
            j = 0;
            for (s.folders, s.num_sub) |f, ns| {
                if (ns == 1 and f.crc != null) {
                    s.sub_crcs[j] = f.crc;
                    j += 1;
                    continue;
                }
                for (0..ns) |_| {
                    s.sub_crcs[j] = digests[di];
                    di += 1;
                    j += 1;
                }
            }
        }
        // 没有 CRC 段时也把文件夹的 CRC 带上
        j = 0;
        for (s.folders, s.num_sub) |f, ns| {
            if (ns == 1 and f.crc != null) s.sub_crcs[j] = f.crc;
            j += ns;
        }
        t = try r.byte();
    } else {
        s.sub_sizes = try a.alloc(u64, s.folders.len);
        s.sub_crcs = try a.alloc(?u32, s.folders.len);
        for (s.folders, s.sub_sizes, s.sub_crcs) |f, *sz, *c| {
            sz.* = f.unpackSize();
            c.* = f.crc;
        }
    }
    if (t != id.end) return error.BadArchive;
    return s;
}

/// 头最大多大（解开后）
const max_header = 256 << 20;

/// 读 7z 的头，列出全部文件。`bytes` 是整个文件（映射的内存），返回的 Db 里的切片可能指向它。
pub fn open(gpa: std.mem.Allocator, bytes: []const u8) Error!Db {
    if (!detect(bytes)) return error.BadArchive;
    var db: Db = .{ .arena = .init(gpa), .packs = &.{}, .folders = &.{}, .files = &.{} };
    errdefer db.deinit();
    const a = db.arena.allocator();
    if (crc32.Crc32.hash(bytes[12..32]) != std.mem.readInt(u32, bytes[8..12], .little)) return error.BadArchive;
    const next_off = std.mem.readInt(u64, bytes[12..20], .little);
    const next_size = std.mem.readInt(u64, bytes[20..28], .little);
    const next_crc = std.mem.readInt(u32, bytes[28..32], .little);
    if (next_size == 0) return db; // 空压缩包
    if (next_off > bytes.len - 32 or next_size > bytes.len - 32 - next_off) return error.BadArchive;
    var hdr = bytes[@intCast(32 + next_off)..][0..@intCast(next_size)];
    if (crc32.Crc32.hash(hdr) != next_crc) return error.BadArchive;

    var r: Reader = .{ .d = hdr };
    var t = try r.byte();
    // 压缩过的头（7-Zip 默认就压缩头）：先按流信息把它解出来，可能套好几层
    while (t == id.encoded_header) {
        const s = try readStreams(&r, a);
        if (s.folders.len == 0) return error.BadArchive;
        const f = s.folders[0];
        if (f.unpackSize() > max_header) return error.TooBig;
        const out = try a.alloc(u8, @intCast(f.unpackSize()));
        try unpackFolder(gpa, bytes, s.packs, f, out, 1);
        hdr = out;
        r = .{ .d = hdr };
        t = try r.byte();
    }
    if (t != id.header) return error.BadArchive;
    t = try r.byte();
    if (t == id.archive_properties) {
        while (try r.byte() != 0) try r.skipData();
        t = try r.byte();
    }
    if (t == id.additional_streams) return error.Unsupported;
    var s: Streams = .{};
    if (t == id.main_streams) {
        s = try readStreams(&r, a);
        t = try r.byte();
    }
    db.packs = s.packs;
    db.folders = s.folders;
    if (t == id.end) return db;
    if (t != id.files_info) return error.BadArchive;

    const n_files = try r.num32();
    var empty_stream: []bool = try a.alloc(bool, n_files);
    @memset(empty_stream, false);
    var empty_file: []bool = &.{};
    var anti: []bool = &.{};
    var names: ?[]const u8 = null;
    const mtimes: []u64 = try a.alloc(u64, n_files);
    @memset(mtimes, 0);
    const attrs: []?u32 = try a.alloc(?u32, n_files);
    @memset(attrs, null);
    var n_empty: usize = 0;
    while (true) {
        const k = try r.byte();
        if (k == id.end) break;
        const size = try r.number();
        var p: Reader = .{ .d = try r.bytes(size) };
        switch (k) {
            id.empty_stream => {
                empty_stream = try p.bits(a, n_files);
                n_empty = std.mem.count(bool, empty_stream, &.{true});
            },
            id.empty_file => empty_file = try p.bits(a, n_empty),
            id.anti => anti = try p.bits(a, n_empty),
            id.name => {
                if (try p.byte() != 0) return error.Unsupported;
                names = p.d[p.i..];
            },
            id.mtime => {
                const def = try p.defined(a, n_files);
                if (try p.byte() != 0) return error.Unsupported;
                for (mtimes, def) |*m, d| {
                    if (d) m.* = try p.u64le();
                }
            },
            id.win_attributes => {
                const def = try p.defined(a, n_files);
                if (try p.byte() != 0) return error.Unsupported;
                for (attrs, def) |*at, d| {
                    if (d) at.* = try p.u32le();
                }
            },
            else => {},
        }
    }

    // 名字：UTF-16LE，每个以 0 结尾（数据不一定按 2 字节对齐，复制一份）
    const nb = names orelse return error.BadArchive;
    if (nb.len % 2 != 0) return error.BadArchive;
    const name_units = try a.alloc(u16, nb.len / 2);
    for (name_units, 0..) |*u, k| u.* = std.mem.readInt(u16, nb[k * 2 ..][0..2], .little);

    var total_sub: usize = 0;
    for (s.num_sub) |ns| total_sub += ns;
    if (n_files - n_empty != total_sub) return error.BadArchive;

    const files = try a.alloc(File, n_files);
    var name_pos: usize = 0;
    var empty_idx: usize = 0;
    var folder: usize = 0;
    var left_in_folder: u32 = 0;
    var off_in_folder: u64 = 0;
    var sub: usize = 0;
    var out_n: usize = 0;
    for (0..n_files) |i| {
        const end = std.mem.indexOfScalarPos(u16, name_units, name_pos, 0) orelse return error.BadArchive;
        const name = name_units[name_pos..end];
        name_pos = end + 1;
        var at = attrs[i];
        // 高 16 位是 Unix 权限（0x8000 = FILE_ATTRIBUTE_UNIX_EXTENSION），只留 Windows 那半
        if (at) |v| at = if (v & 0x8000 != 0) v & 0x7FFF else v;
        if (empty_stream[i]) {
            const is_empty_file = empty_idx < empty_file.len and empty_file[empty_idx];
            const is_anti = empty_idx < anti.len and anti[empty_idx];
            empty_idx += 1;
            if (is_anti) continue;
            files[out_n] = .{ .name = name, .dir = !is_empty_file, .size = 0, .folder = null, .off = 0, .crc = null, .mtime = mtimes[i], .attrs = at };
            out_n += 1;
            continue;
        }
        while (left_in_folder == 0) {
            if (folder >= s.folders.len) return error.BadArchive;
            if (s.num_sub[folder] != 0 and off_in_folder == 0 and left_in_folder == 0) {
                left_in_folder = s.num_sub[folder];
                break;
            }
            folder += 1;
            off_in_folder = 0;
        }
        const size = s.sub_sizes[sub];
        files[out_n] = .{ .name = name, .dir = false, .size = size, .folder = @intCast(folder), .off = off_in_folder, .crc = s.sub_crcs[sub], .mtime = mtimes[i], .attrs = at };
        out_n += 1;
        sub += 1;
        off_in_folder += size;
        left_in_folder -= 1;
        if (left_in_folder == 0) {
            folder += 1;
            off_in_folder = 0;
        }
    }
    db.files = files[0..out_n];
    return db;
}

/// 把文件夹 `f` 整个解到 `out`（长度必须是 f.unpackSize()），校验文件夹的 CRC（有的话）。
/// LZMA2 流里有多段各自重置字典的（7-Zip 多线程压缩的），用最多 `threads` 个线程并行解。
pub fn unpackFolder(gpa: std.mem.Allocator, bytes: []const u8, packs: []const Pack, f: Folder, out: []u8, threads: usize) Error!void {
    if (out.len != f.unpackSize()) return error.BadArchive;
    try decodeCoder(gpa, bytes, packs, f, f.main, out, threads);
    if (f.crc) |c| {
        if (crc32.Crc32.hash(out) != c) return error.BadArchive;
    }
}

const Input = struct {
    data: []const u8,
    temp: ?[]u8 = null,
    fn deinit(self: *Input) void {
        if (self.temp) |tb| std.heap.page_allocator.free(tb);
    }
};

/// 第 `in_index` 个输入流的数据：绑到另一个编码器的输出就递归解出来（临时内存），否则是打包流。
fn inputOf(gpa: std.mem.Allocator, bytes: []const u8, packs: []const Pack, f: Folder, in_index: u32, threads: usize) Error!Input {
    for (f.bonds) |b| {
        if (b[0] != in_index) continue;
        if (b[1] >= f.coders.len) return error.BadArchive;
        const size = f.unpack_sizes[b[1]];
        if (size > std.math.maxInt(usize)) return error.TooBig;
        const temp = try std.heap.page_allocator.alloc(u8, @intCast(size));
        errdefer std.heap.page_allocator.free(temp);
        try decodeCoder(gpa, bytes, packs, f, b[1], temp, threads);
        return .{ .data = temp, .temp = temp };
    }
    const k = std.mem.indexOfScalar(u32, f.packed_streams, in_index) orelse return error.BadArchive;
    const pi = f.first_pack + k;
    if (pi >= packs.len) return error.BadArchive;
    const p = packs[pi];
    if (p.off > bytes.len - 32 or p.size > bytes.len - 32 - p.off) return error.BadArchive;
    return .{ .data = bytes[@intCast(32 + p.off)..][0..@intCast(p.size)] };
}

/// 编码器 `ci` 的输入流对应的数据：要么是另一个编码器的输出（递归解出来，放在临时内存），要么是打包流。
fn decodeCoder(gpa: std.mem.Allocator, bytes: []const u8, packs: []const Pack, f: Folder, ci: u32, out: []u8, threads: usize) Error!void {
    const c = f.coders[ci];
    var in_index: u32 = 0;
    for (f.coders[0..ci]) |p| in_index += p.num_in;
    if (c.method == method.bcj2) {
        // BCJ2：4 个输入（主流、CALL 目标、JMP 目标、区间编码的“转没转”标记）
        if (c.num_in != 4) return error.BadArchive;
        var ins: [4]Input = undefined;
        var got: usize = 0;
        defer for (ins[0..got]) |*x| x.deinit();
        while (got < 4) : (got += 1) ins[got] = try inputOf(gpa, bytes, packs, f, in_index + @as(u32, @intCast(got)), threads);
        bcj2Decode(ins[0].data, ins[1].data, ins[2].data, ins[3].data, out) catch return error.BadArchive;
        return;
    }
    if (c.num_in != 1) return error.Unsupported;
    var src_in = try inputOf(gpa, bytes, packs, f, in_index, threads);
    defer src_in.deinit();
    const input = src_in.data;
    switch (c.method) {
        method.copy => {
            if (input.len < out.len) return error.BadArchive;
            @memcpy(out, input[0..out.len]);
        },
        method.lzma2 => {
            if (c.props.len < 1) return error.BadArchive;
            lzma.decodeLzma2Threads(gpa, c.props[0], input, out, threads) catch |e| return mapLzma(e);
        },
        method.lzma1 => lzma.decodeLzma(gpa, c.props, input, out) catch |e| return mapLzma(e),
        method.deflate => {
            var in: std.Io.Reader = .fixed(input);
            var window: [std.compress.flate.max_window_len]u8 = undefined;
            var d: std.compress.flate.Decompress = .init(&in, .raw, &window);
            d.reader.readSliceAll(out) catch return error.BadArchive;
        },
        method.bcj_x86, method.bcj_7z => {
            if (input.len != out.len) return error.BadArchive;
            @memcpy(out, input);
            x86Decode(out);
        },
        method.arm64 => {
            if (input.len != out.len) return error.BadArchive;
            // 属性是可选的 4 字节起始偏移；7-Zip 默认 0
            if (c.props.len == 4 and std.mem.readInt(u32, c.props[0..4], .little) != 0) return error.Unsupported;
            @memcpy(out, input);
            arm64Decode(out);
        },
        method.delta => {
            if (input.len != out.len) return error.BadArchive;
            const dist: usize = @as(usize, if (c.props.len > 0) c.props[0] else 0) + 1;
            @memcpy(out, input);
            deltaDecode(out, dist);
        },
        method.aes => return error.Encrypted,
        else => return error.Unsupported,
    }
}

fn mapLzma(e: lzma.Error) Error {
    return switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        error.BadData => error.BadArchive,
    };
}

/// Delta 过滤器解码：每个字节加上 `dist` 个字节之前的（已解码的）字节。
pub fn deltaDecode(buf: []u8, dist: usize) void {
    var i = dist;
    while (i < buf.len) : (i += 1) buf[i] +%= buf[i - dist];
}

/// ARM64 过滤器解码（xz 和 7z 用同一个，起始偏移 0）：把 BL 的 26 位和 ADRP 的 ±512 MiB 范围内的
/// 绝对地址还原成相对地址。照 xz 的 src/liblzma/simple/arm64.c（0BSD）的 arm64_code（is_encoder = false）移植。
pub fn arm64Decode(data: []u8) void {
    var i: usize = 0;
    while (i + 4 <= data.len) : (i += 4) {
        const pc: u32 = @truncate(i);
        var instr = std.mem.readInt(u32, data[i..][0..4], .little);
        if (instr >> 26 == 0x25) {
            const src = instr;
            instr = 0x94000000 | ((src -% (pc >> 2)) & 0x03FFFFFF);
        } else if (instr & 0x9F000000 == 0x90000000) {
            const src = ((instr >> 29) & 3) | ((instr >> 3) & 0x001FFFFC);
            if ((src +% 0x00020000) & 0x001C0000 != 0) continue;
            const dest = src -% (pc >> 12);
            instr &= 0x9000001F;
            instr |= (dest & 3) << 29;
            instr |= (dest & 0x0003FFFC) << 3;
            instr |= (0 -% (dest & 0x00020000)) & 0x00E00000;
        } else continue;
        std.mem.writeInt(u32, data[i..][0..4], instr, .little);
    }
}

/// BCJ2 解码（x86 的 CALL / JMP / Jcc 目标地址拆到单独的流里，是否转换用区间编码记）。
/// 照 LZMA SDK 的 C/Bcj2.c（2008-10-04，public domain）的 Bcj2_Decode 移植。
pub fn bcj2Decode(main: []const u8, call: []const u8, jump: []const u8, rc: []const u8, out: []u8) error{BadData}!void {
    var probs: [258]u16 = @splat(1024);
    if (rc.len < 5) return error.BadData;
    var code: u32 = 0;
    for (rc[0..5]) |b| code = (code << 8) | b;
    var range: u32 = 0xFFFFFFFF;
    var rpos: usize = 5;
    var in_pos: usize = 0;
    var out_pos: usize = 0;
    var call_pos: usize = 0;
    var jump_pos: usize = 0;
    var prev: u8 = 0;
    if (out.len == 0) return;
    while (true) {
        // 普通字节整段照抄，碰到 E8 / E9 / 0F 8x 停下
        var limit = @min(main.len - in_pos, out.len - out_pos);
        while (limit != 0) {
            const b = main[in_pos];
            out[out_pos] = b;
            out_pos += 1;
            if (isJ(prev, b)) break;
            in_pos += 1;
            prev = b;
            limit -= 1;
        }
        if (limit == 0 or out_pos == out.len) break;
        const b = main[in_pos];
        in_pos += 1;
        const pi: usize = if (b == 0xE8) prev else if (b == 0xE9) 256 else 257;
        const ttt: u32 = probs[pi];
        const bound = (range >> 11) * ttt;
        const converted = code >= bound;
        if (!converted) {
            range = bound;
            probs[pi] = @intCast(ttt + ((2048 - ttt) >> 5));
            prev = b;
        } else {
            range -= bound;
            code -= bound;
            probs[pi] = @intCast(ttt - (ttt >> 5));
        }
        if (range < 1 << 24) {
            if (rpos == rc.len) return error.BadData;
            range <<= 8;
            code = (code << 8) | rc[rpos];
            rpos += 1;
        }
        if (!converted) continue;
        const src = if (b == 0xE8) blk: {
            if (call.len - call_pos < 4) return error.BadData;
            call_pos += 4;
            break :blk call[call_pos - 4 ..][0..4];
        } else blk: {
            if (jump.len - jump_pos < 4) return error.BadData;
            jump_pos += 4;
            break :blk jump[jump_pos - 4 ..][0..4];
        };
        const dest = std.mem.readInt(u32, src, .big) -% @as(u32, @truncate(out_pos + 4));
        var k: usize = 0;
        while (k < 4) : (k += 1) {
            out[out_pos] = @truncate(dest >> @intCast(8 * k));
            out_pos += 1;
            if (out_pos == out.len) return;
        }
        prev = @truncate(dest >> 24);
    }
    if (out_pos != out.len) return error.BadData;
}

inline fn isJ(b0: u8, b1: u8) bool {
    return b1 & 0xFE == 0xE8 or (b0 == 0x0F and b1 & 0xF0 == 0x80);
}

/// BCJ（x86）过滤器解码，整块一次做完（ip 从 0 开始）。照 LZMA SDK 的 C/Bra86.c 的 x86_Convert（encoding = 0）移植。
pub fn x86Decode(data: []u8) void {
    if (data.len < 5) return;
    const size = data.len - 4;
    const ip: u32 = 5;
    var mask: u32 = 0;
    var pos: usize = 0;
    while (true) {
        var p = pos;
        while (p < size and data[p] & 0xFE != 0xE8) p += 1;
        const d = p - pos;
        pos = p;
        if (p >= size) return;
        if (d > 2) {
            mask = 0;
        } else {
            mask >>= @intCast(d);
            if (mask != 0 and (mask > 4 or mask == 3 or test86(data[p + (mask >> 1) + 1]))) {
                mask = (mask >> 1) | 4;
                pos += 1;
                continue;
            }
        }
        if (test86(data[p + 4])) {
            var v = std.mem.readInt(u32, data[p + 1 ..][0..4], .little);
            const cur = ip +% @as(u32, @truncate(pos));
            pos += 5;
            v -%= cur;
            if (mask != 0) {
                const sh: u5 = @intCast((mask & 6) << 2);
                if (test86(@truncate(v >> sh))) {
                    v ^= (@as(u32, 0x100) << sh) -% 1;
                    v -%= cur;
                }
                mask = 0;
            }
            data[p + 1] = @truncate(v);
            data[p + 2] = @truncate(v >> 8);
            data[p + 3] = @truncate(v >> 16);
            data[p + 4] = 0 -% @as(u8, @truncate((v >> 24) & 1));
        } else {
            mask = (mask >> 1) | 4;
            pos += 1;
        }
    }
}

inline fn test86(b: u8) bool {
    return (b +% 1) & 0xFE == 0;
}

// ---------------------------------------------------------------- tests
// 测试数据见 testdata/README.md（Python 的 lzma 模块压的原始流；7z 包是照 7zFormat.txt 拼的）。

const testing = std.testing;

test "bcj + lzma2 chain matches liblzma" {
    const gpa = testing.allocator;
    const want = @embedFile("testdata/bcj_plain.bin");
    const out = try gpa.alloc(u8, want.len);
    defer gpa.free(out);
    try lzma.decodeLzma2(gpa, 16, @embedFile("testdata/bcj_lzma2.bin"), out);
    try testing.expect(!std.mem.eql(u8, want, out)); // 过滤过的不一样
    x86Decode(out);
    try testing.expectEqualSlices(u8, want, out);
}

test "delta + lzma2 chain matches liblzma" {
    const gpa = testing.allocator;
    const want = @embedFile("testdata/lzma_plain.bin");
    const out = try gpa.alloc(u8, want.len);
    defer gpa.free(out);
    try lzma.decodeLzma2(gpa, 16, @embedFile("testdata/delta_lzma2.bin"), out);
    deltaDecode(out, 4);
    try testing.expectEqualSlices(u8, want, out);
}

test "BCJ2 7z（4 个输入流的编码器）" {
    const gpa = testing.allocator;
    const bytes = @embedFile("testdata/bcj2.7z");
    var db = try open(gpa, bytes);
    defer db.deinit();
    try testing.expectEqual(@as(usize, 1), db.folders.len);
    const want = @embedFile("testdata/bcj2_plain.bin");
    const out = try gpa.alloc(u8, want.len);
    defer gpa.free(out);
    try unpackFolder(gpa, bytes, db.packs, db.folders[0], out, 2);
    try testing.expectEqualSlices(u8, want, out);
}

test "7z archive" {
    const gpa = testing.allocator;
    const bytes = @embedFile("testdata/sample.7z");
    var db = try open(gpa, bytes);
    defer db.deinit();
    var found: usize = 0;
    for (db.files) |f| {
        var nb: [256]u8 = undefined;
        const n = try std.unicode.utf16LeToUtf8(&nb, f.name);
        const name = nb[0..n];
        if (std.mem.eql(u8, name, "dir")) {
            try testing.expect(f.dir);
            found += 1;
        } else if (std.mem.eql(u8, name, "dir/a.txt")) {
            try testing.expectEqual(@as(u64, 5), f.size);
            const fo = db.folders[f.folder.?];
            const out = try gpa.alloc(u8, @intCast(fo.unpackSize()));
            defer gpa.free(out);
            try unpackFolder(gpa, bytes, db.packs, fo, out, 2);
            try testing.expectEqualStrings("hello", out[@intCast(f.off)..][0..5]);
            try testing.expectEqual(crc32.Crc32.hash("hello"), f.crc.?);
            found += 1;
        } else if (std.mem.eql(u8, name, "dir/empty.txt")) {
            try testing.expect(!f.dir and f.size == 0);
            found += 1;
        } else if (std.mem.eql(u8, name, "big.bin")) {
            const fo = db.folders[f.folder.?];
            const out = try gpa.alloc(u8, @intCast(fo.unpackSize()));
            defer gpa.free(out);
            try unpackFolder(gpa, bytes, db.packs, fo, out, 2);
            try testing.expectEqualSlices(u8, @embedFile("testdata/lzma_plain.bin"), out[@intCast(f.off)..][0..@intCast(f.size)]);
            found += 1;
        } else if (std.mem.eql(u8, name, "\u{6587}\u{4ef6}.txt")) {
            found += 1;
        }
    }
    try testing.expectEqual(@as(usize, 5), found);
}
