//! 从文件头读图片尺寸和音视频时长（详细信息视图的“尺寸”“时长”列、详细信息窗格）。
//!
//! 资源管理器走属性系统（每个文件 CoCreate 一个属性处理程序、打开文件、解析、组 PROPVARIANT），
//! 这里只读用得到的那几个字节，格式都按规范写：
//!   * PNG：IHDR（https://www.w3.org/TR/png-3/#11IHDR）
//!   * GIF：逻辑屏幕描述符（https://www.w3.org/Graphics/GIF/spec-gif89a.txt 第 18 节）
//!   * BMP：BITMAPINFOHEADER / BITMAPCOREHEADER
//!     （https://learn.microsoft.com/windows/win32/api/wingdi/ns-wingdi-bitmapinfoheader）
//!   * JPEG：逐段跳到 SOFn（ITU-T T.81 附录 B.2）
//!   * WebP：VP8 / VP8L / VP8X 块（RFC 9649）
//!   * WAV：fmt 块的每秒字节数 + data 块大小
//!   * FLAC：STREAMINFO 的采样率和总采样数（RFC 9639 第 8.2 节）
//!   * MP4 / MOV / M4A：moov → mvhd 的 timescale 和 duration（ISO/IEC 14496-12 8.2.2）
//!   * MP3：Xing / Info / VBRI 头里的帧数，没有就按第一帧的码率算（恒定码率）
//! 认不出来的返回 null，交给属性系统。

const std = @import("std");

/// 随机读：`readAt` 返回实际读到的字节数（文件尾之后是 0）。
pub const Source = struct {
    ctx: *const anyopaque,
    size: u64,
    readAt: *const fn (ctx: *const anyopaque, off: u64, buf: []u8) usize,

    fn read(s: Source, off: u64, buf: []u8) []u8 {
        if (off >= s.size) return buf[0..0];
        return buf[0..s.readAt(s.ctx, off, buf)];
    }

    /// 测试和内存里的数据用。
    pub fn fromSlice(data: *const []const u8) Source {
        const F = struct {
            fn f(ctx: *const anyopaque, off: u64, buf: []u8) usize {
                const d: *const []const u8 = @ptrCast(@alignCast(ctx));
                if (off >= d.len) return 0;
                const n = @min(buf.len, d.len - @as(usize, @intCast(off)));
                @memcpy(buf[0..n], d.*[@intCast(off)..][0..n]);
                return n;
            }
        };
        return .{ .ctx = @ptrCast(data), .size = data.len, .readAt = F.f };
    }
};

pub const Size = struct { w: u32, h: u32 };

pub const Kind = enum { image, audio_video };

/// 按扩展名（小写 ASCII，不带点）看是哪一类，返回 null 表示这里不管。
pub fn kindOf(ext: []const u8) ?Kind {
    const map = std.StaticStringMap(Kind).initComptime(.{
        .{ "png", .image },       .{ "gif", .image },       .{ "bmp", .image },        .{ "dib", .image },
        .{ "jpg", .image },       .{ "jpeg", .image },      .{ "jpe", .image },        .{ "jfif", .image },
        .{ "webp", .image },      .{ "wav", .audio_video }, .{ "flac", .audio_video }, .{ "mp3", .audio_video },
        .{ "mp4", .audio_video }, .{ "m4v", .audio_video }, .{ "m4a", .audio_video },  .{ "mov", .audio_video },
        .{ "3gp", .audio_video },
    });
    return map.get(ext);
}

inline fn be16(b: []const u8) u16 {
    return std.mem.readInt(u16, b[0..2], .big);
}
inline fn be32(b: []const u8) u32 {
    return std.mem.readInt(u32, b[0..4], .big);
}
inline fn be64(b: []const u8) u64 {
    return std.mem.readInt(u64, b[0..8], .big);
}
inline fn le16(b: []const u8) u16 {
    return std.mem.readInt(u16, b[0..2], .little);
}
inline fn le32(b: []const u8) u32 {
    return std.mem.readInt(u32, b[0..4], .little);
}

// ---------------------------------------------------------------- 图片

/// 图片尺寸（像素）。
pub fn imageSize(src: Source) ?Size {
    var hb: [32]u8 = undefined;
    const h = src.read(0, &hb);
    if (h.len >= 24 and std.mem.eql(u8, h[0..8], "\x89PNG\r\n\x1a\n") and std.mem.eql(u8, h[12..16], "IHDR")) {
        return .{ .w = be32(h[16..]), .h = be32(h[20..]) };
    }
    if (h.len >= 10 and (std.mem.eql(u8, h[0..6], "GIF87a") or std.mem.eql(u8, h[0..6], "GIF89a"))) {
        return .{ .w = le16(h[6..]), .h = le16(h[8..]) };
    }
    if (h.len >= 26 and h[0] == 'B' and h[1] == 'M') {
        const hdr = le32(h[14..]);
        if (hdr == 12) return .{ .w = le16(h[18..]), .h = le16(h[20..]) };
        if (hdr >= 40) {
            const w: i32 = @bitCast(le32(h[18..]));
            const ht: i32 = @bitCast(le32(h[22..]));
            return .{ .w = @abs(w), .h = @abs(ht) }; // 高度为负表示自上而下存
        }
        return null;
    }
    if (h.len >= 30 and std.mem.eql(u8, h[0..4], "RIFF") and std.mem.eql(u8, h[8..12], "WEBP")) return webpSize(h);
    if (h.len >= 4 and h[0] == 0xFF and h[1] == 0xD8) return jpegSize(src);
    return null;
}

fn webpSize(h: []const u8) ?Size {
    const fourcc = h[12..16];
    if (std.mem.eql(u8, fourcc, "VP8 ")) {
        // 帧标签 3 字节 + 起始码 9d 01 2a，然后是 14 位宽、14 位高（高 2 位是缩放）
        if (h[23] != 0x9d or h[24] != 0x01 or h[25] != 0x2a) return null;
        return .{ .w = le16(h[26..]) & 0x3fff, .h = le16(h[28..]) & 0x3fff };
    }
    if (std.mem.eql(u8, fourcc, "VP8L")) {
        if (h[20] != 0x2f) return null;
        const bits = le32(h[21..]);
        return .{ .w = (bits & 0x3fff) + 1, .h = ((bits >> 14) & 0x3fff) + 1 };
    }
    if (std.mem.eql(u8, fourcc, "VP8X")) {
        const w = @as(u32, h[24]) | @as(u32, h[25]) << 8 | @as(u32, h[26]) << 16;
        const ht = @as(u32, h[27]) | @as(u32, h[28]) << 8 | @as(u32, h[29]) << 16;
        return .{ .w = w + 1, .h = ht + 1 };
    }
    return null;
}

fn jpegSize(src: Source) ?Size {
    var off: u64 = 2;
    var b: [10]u8 = undefined;
    var guard: u32 = 0;
    while (off + 4 <= src.size and guard < 4096) : (guard += 1) {
        const m = src.read(off, &b);
        if (m.len < 4) return null;
        if (m[0] != 0xFF) return null;
        const code = m[1];
        if (code == 0xFF) { // 填充字节
            off += 1;
            continue;
        }
        if (code == 0xD8 or code == 0x01 or (code >= 0xD0 and code <= 0xD7)) {
            off += 2;
            continue;
        }
        if (code == 0xD9 or code == 0xDA) return null; // 到图像数据了还没有 SOF
        const len = be16(m[2..]);
        if (len < 2) return null;
        // SOF0..SOF15，除了 DHT（C4）、JPG（C8）、DAC（CC）
        if (code >= 0xC0 and code <= 0xCF and code != 0xC4 and code != 0xC8 and code != 0xCC) {
            if (m.len < 9) return null;
            return .{ .w = be16(m[7..]), .h = be16(m[5..]) };
        }
        off += 2 + @as(u64, len);
    }
    return null;
}

// ---------------------------------------------------------------- 时长

/// 时长（毫秒）。`ext` 小写不带点，用来先挑解析器（MP3 没有可靠的魔数）。
pub fn durationMs(src: Source, ext: []const u8) ?u64 {
    var hb: [16]u8 = undefined;
    const h = src.read(0, &hb);
    if (h.len >= 12 and std.mem.eql(u8, h[0..4], "RIFF") and std.mem.eql(u8, h[8..12], "WAVE")) return wavMs(src);
    if (h.len >= 4 and std.mem.eql(u8, h[0..4], "fLaC")) return flacMs(src);
    if (h.len >= 8 and (std.mem.eql(u8, h[4..8], "ftyp") or std.mem.eql(u8, h[4..8], "moov") or std.mem.eql(u8, h[4..8], "mdat") or std.mem.eql(u8, h[4..8], "wide") or std.mem.eql(u8, h[4..8], "free"))) return mp4Ms(src);
    if (std.mem.eql(u8, ext, "mp3")) return mp3Ms(src);
    return null;
}

fn wavMs(src: Source) ?u64 {
    var off: u64 = 12;
    var byte_rate: u32 = 0;
    var b: [20]u8 = undefined;
    var guard: u32 = 0;
    while (off + 8 <= src.size and guard < 1024) : (guard += 1) {
        const c = src.read(off, &b);
        if (c.len < 8) return null;
        const sz = le32(c[4..]);
        if (std.mem.eql(u8, c[0..4], "fmt ")) {
            if (c.len < 20) return null;
            byte_rate = le32(c[16..]); // fmt 数据（块头 8 字节之后）第 8 字节起是每秒字节数
        } else if (std.mem.eql(u8, c[0..4], "data")) {
            if (byte_rate == 0) return null;
            // data 块的大小可能写得比文件还大（录音中断），按实际剩下的算
            const avail = src.size - (off + 8);
            return @min(@as(u64, sz), avail) * 1000 / byte_rate;
        }
        off += 8 + @as(u64, sz) + (sz & 1); // 块按偶数对齐
    }
    return null;
}

fn flacMs(src: Source) ?u64 {
    var b: [26]u8 = undefined;
    const h = src.read(0, &b);
    if (h.len < 26 or (h[4] & 0x7f) != 0) return null; // 第一个元数据块必须是 STREAMINFO
    const s = h[8..];
    const rate = @as(u32, s[10]) << 12 | @as(u32, s[11]) << 4 | s[12] >> 4;
    const total = @as(u64, s[13] & 0x0f) << 32 | be32(s[14..]);
    if (rate == 0) return null;
    return total * 1000 / rate;
}

/// ISO BMFF：在 [from, to) 里找类型为 `want` 的盒子，返回（数据起点, 数据长度）。
fn findBox(src: Source, from: u64, to: u64, want: *const [4]u8) ?[2]u64 {
    var off = from;
    var b: [16]u8 = undefined;
    var guard: u32 = 0;
    while (off + 8 <= to and guard < 100_000) : (guard += 1) {
        const h = src.read(off, &b);
        if (h.len < 8) return null;
        var size: u64 = be32(h);
        var hdr: u64 = 8;
        if (size == 1) {
            if (h.len < 16) return null;
            size = be64(h[8..]);
            hdr = 16;
        } else if (size == 0) size = to - off;
        if (size < hdr) return null;
        if (std.mem.eql(u8, h[4..8], want)) return .{ off + hdr, size - hdr };
        off += size;
    }
    return null;
}

fn mp4Ms(src: Source) ?u64 {
    const moov = findBox(src, 0, src.size, "moov") orelse return null;
    const mvhd = findBox(src, moov[0], moov[0] + moov[1], "mvhd") orelse return null;
    var b: [32]u8 = undefined;
    const d = src.read(mvhd[0], &b);
    if (d.len < 20) return null;
    // 版本 0：创建 / 修改时间各 4 字节；版本 1：各 8 字节
    const scale: u32, const dur: u64 = if (d[0] == 1) blk: {
        if (d.len < 32) return null;
        break :blk .{ be32(d[20..]), be64(d[24..]) };
    } else .{ be32(d[12..]), be32(d[16..]) };
    if (scale == 0 or dur == std.math.maxInt(u64) or dur == std.math.maxInt(u32)) return null;
    return dur * 1000 / scale;
}

const mp3_bitrates = [2][16]u16{
    // MPEG-1 Layer III
    .{ 0, 32, 40, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320, 0 },
    // MPEG-2 / 2.5 Layer III
    .{ 0, 8, 16, 24, 32, 40, 48, 56, 64, 80, 96, 112, 128, 144, 160, 0 },
};
const mp3_rates = [3][3]u32{
    .{ 44100, 48000, 32000 }, // MPEG-1
    .{ 22050, 24000, 16000 }, // MPEG-2
    .{ 11025, 12000, 8000 }, // MPEG-2.5
};

fn mp3Ms(src: Source) ?u64 {
    var start: u64 = 0;
    var b: [64]u8 = undefined;
    var h = src.read(0, b[0..10]);
    if (h.len == 10 and std.mem.eql(u8, h[0..3], "ID3")) {
        // ID3v2：4 个“同步安全”字节（每字节 7 位）的标签大小，有尾部标记再加 10
        const sz = @as(u64, h[6] & 0x7f) << 21 | @as(u64, h[7] & 0x7f) << 14 | @as(u64, h[8] & 0x7f) << 7 | (h[9] & 0x7f);
        start = 10 + sz + (if (h[5] & 0x10 != 0) @as(u64, 10) else 0);
    }
    // 找第一个帧同步（最多往后看 64 KiB）
    var buf: [4096]u8 = undefined;
    var pos = start;
    const limit = @min(src.size, start + 64 * 1024);
    const frame: u64 = outer: while (pos < limit) {
        const chunk = src.read(pos, &buf);
        if (chunk.len < 4) return null;
        var i: usize = 0;
        while (i + 3 < chunk.len) : (i += 1) {
            if (chunk[i] == 0xFF and chunk[i + 1] & 0xE0 == 0xE0 and validMp3Header(chunk[i..][0..4])) break :outer pos + i;
        }
        pos += chunk.len - 3;
    } else return null;
    h = src.read(frame, &b);
    if (h.len < 4) return null;
    const ver_bits = (h[1] >> 3) & 3; // 3 = MPEG-1，2 = MPEG-2，0 = MPEG-2.5
    const mpeg1 = ver_bits == 3;
    const rate = mp3_rates[if (mpeg1) 0 else if (ver_bits == 2) 1 else 2][(h[2] >> 2) & 3];
    const kbps: u64 = mp3_bitrates[if (mpeg1) 0 else 1][h[2] >> 4];
    const mono = (h[3] >> 6) == 3;
    const spf: u64 = if (mpeg1) 1152 else 576; // 每帧采样数（Layer III）
    // Xing / Info：在边信息之后
    const side: usize = if (mpeg1) (if (mono) 17 else 32) else (if (mono) 9 else 17);
    if (h.len >= 4 + side + 12) {
        const x = h[4 + side ..];
        if ((std.mem.eql(u8, x[0..4], "Xing") or std.mem.eql(u8, x[0..4], "Info")) and be32(x[4..]) & 1 != 0) {
            return be32(x[8..]) * spf * 1000 / rate;
        }
    }
    // VBRI（Fraunhofer）：固定在帧头后 32 字节
    if (h.len >= 36 + 18 and std.mem.eql(u8, h[36..40], "VBRI")) return be32(h[36 + 14 ..]) * spf * 1000 / rate;
    if (kbps == 0) return null;
    // 恒定码率：音频字节数 / 码率；文件尾的 ID3v1（128 字节 "TAG"）不算
    var end = src.size;
    var tb: [3]u8 = undefined;
    if (end >= 128 and std.mem.eql(u8, src.read(end - 128, &tb), "TAG")) end -= 128;
    if (end <= frame) return null;
    return (end - frame) * 8 / kbps;
}

fn validMp3Header(h: *const [4]u8) bool {
    const ver = (h[1] >> 3) & 3;
    const layer = (h[1] >> 1) & 3;
    const br = h[2] >> 4;
    const sr = (h[2] >> 2) & 3;
    return ver != 1 and layer == 1 and br != 0 and br != 15 and sr != 3;
}

// ---------------------------------------------------------------- 显示

/// “1920 × 1080”。
pub fn formatSize(buf: []u16, s: Size) []u16 {
    var tmp: [40]u8 = undefined;
    const txt = std.fmt.bufPrint(&tmp, "{d} × {d}", .{ s.w, s.h }) catch return buf[0..0];
    const n = std.unicode.utf8ToUtf16Le(buf, txt) catch 0;
    return buf[0..n];
}

/// “00:03:25”（和资源管理器一样，时分秒，不足一秒按一秒）。
pub fn formatDuration(buf: []u16, ms: u64) []u16 {
    const s = (ms + 999) / 1000;
    var tmp: [32]u8 = undefined;
    const txt = std.fmt.bufPrint(&tmp, "{d:0>2}:{d:0>2}:{d:0>2}", .{ s / 3600, s / 60 % 60, s % 60 }) catch return buf[0..0];
    const n = std.unicode.utf8ToUtf16Le(buf, txt) catch 0;
    return buf[0..n];
}

// ---------------------------------------------------------------- 测试

const t = std.testing;

fn sizeOf(bytes: []const u8) ?Size {
    return imageSize(.fromSlice(&bytes));
}

test "PNG / GIF / BMP / WebP 尺寸" {
    const png = "\x89PNG\r\n\x1a\n\x00\x00\x00\x0dIHDR\x00\x00\x07\x80\x00\x00\x04\x38\x08\x02\x00\x00\x00";
    try t.expectEqual(Size{ .w = 1920, .h = 1080 }, sizeOf(png).?);
    try t.expectEqual(Size{ .w = 640, .h = 480 }, sizeOf("GIF89a\x80\x02\xe0\x01\x00\x00").?);
    var bmp = @as([54]u8, @splat(0));
    bmp[0] = 'B';
    bmp[1] = 'M';
    std.mem.writeInt(u32, bmp[14..18], 40, .little);
    std.mem.writeInt(i32, bmp[18..22], 300, .little);
    std.mem.writeInt(i32, bmp[22..26], -200, .little); // 自上而下
    try t.expectEqual(Size{ .w = 300, .h = 200 }, sizeOf(&bmp).?);
    var vp8l = @as([30]u8, @splat(0));
    @memcpy(vp8l[0..4], "RIFF");
    @memcpy(vp8l[8..16], "WEBPVP8L");
    vp8l[20] = 0x2f;
    std.mem.writeInt(u32, vp8l[21..25], (99) | (49 << 14), .little);
    try t.expectEqual(Size{ .w = 100, .h = 50 }, sizeOf(&vp8l).?);
    var vp8x = @as([30]u8, @splat(0));
    @memcpy(vp8x[0..4], "RIFF");
    @memcpy(vp8x[8..16], "WEBPVP8X");
    vp8x[24] = 0xff; // 宽 - 1 = 0x0003ff
    vp8x[25] = 0x03;
    vp8x[27] = 0x1f; // 高 - 1 = 0x00001f
    try t.expectEqual(Size{ .w = 1024, .h = 32 }, sizeOf(&vp8x).?);
    try t.expect(sizeOf("not an image at all, sorry") == null);
}

test "JPEG：跳过 APP 段找到 SOF" {
    const jpg = "\xff\xd8" ++ "\xff\xe0\x00\x10JFIF\x00\x01\x01\x00\x00\x01\x00\x01\x00\x00" ++
        "\xff\xdb\x00\x04\x00\x00" ++ // DQT（假的，只看长度）
        "\xff\xc2\x00\x11\x08\x02\x58\x03\x20\x03\x01\x22\x00\x02\x11\x01\x03\x11\x01" ++ // SOF2：高 600、宽 800
        "\xff\xda\x00\x02";
    try t.expectEqual(Size{ .w = 800, .h = 600 }, sizeOf(jpg).?);
    // 没有 SOF 就到了 SOS
    try t.expect(sizeOf("\xff\xd8\xff\xda\x00\x02") == null);
}

fn durOf(bytes: []const u8, ext: []const u8) ?u64 {
    return durationMs(.fromSlice(&bytes), ext);
}

test "WAV / FLAC / MP4 时长" {
    // WAV：44100 Hz 16 位立体声，每秒 176400 字节，data 352800 字节 = 2 秒（数据本身不用真的有）
    var wav: [44]u8 = undefined;
    @memcpy(wav[0..4], "RIFF");
    std.mem.writeInt(u32, wav[4..8], 36 + 352800, .little);
    @memcpy(wav[8..16], "WAVEfmt ");
    std.mem.writeInt(u32, wav[16..20], 16, .little);
    std.mem.writeInt(u16, wav[20..22], 1, .little);
    std.mem.writeInt(u16, wav[22..24], 2, .little);
    std.mem.writeInt(u32, wav[24..28], 44100, .little);
    std.mem.writeInt(u32, wav[28..32], 176400, .little);
    std.mem.writeInt(u16, wav[32..34], 4, .little);
    std.mem.writeInt(u16, wav[34..36], 16, .little);
    @memcpy(wav[36..40], "data");
    std.mem.writeInt(u32, wav[40..44], 352800, .little);
    var big: [44 + 352800]u8 = undefined;
    @memcpy(big[0..44], &wav);
    try t.expectEqual(@as(u64, 2000), durOf(&big, "wav").?);
    // data 写得比文件大：按实际剩下的（这里只有 44 字节头 + 0 字节数据）
    try t.expectEqual(@as(u64, 0), durOf(&wav, "wav").?);

    // FLAC：48000 Hz，总采样 48000 * 3 = 144000 → 3 秒
    var fl = @as([42]u8, @splat(0));
    @memcpy(fl[0..4], "fLaC");
    fl[4] = 0x80; // 最后一个块，类型 0
    fl[7] = 34;
    const s = fl[8..];
    // 采样率 20 位 = 48000 = 0x0BB80
    s[10] = 0x0B;
    s[11] = 0xB8;
    s[12] = 0x00 | (1 << 1); // 低 4 位：声道数 - 1 和位深的一部分
    std.mem.writeInt(u32, s[14..18], 144000, .big);
    try t.expectEqual(@as(u64, 3000), durOf(&fl, "flac").?);

    // MP4：ftyp + moov(mvhd v0, timescale 1000, duration 12345)
    var mp4: [16 + 8 + 8 + 100]u8 = @splat(0);
    std.mem.writeInt(u32, mp4[0..4], 16, .big);
    @memcpy(mp4[4..12], "ftypisom");
    std.mem.writeInt(u32, mp4[16..20], 8 + 8 + 100, .big);
    @memcpy(mp4[20..24], "moov");
    std.mem.writeInt(u32, mp4[24..28], 8 + 100, .big);
    @memcpy(mp4[28..32], "mvhd");
    const d = mp4[32..];
    std.mem.writeInt(u32, d[12..16], 1000, .big);
    std.mem.writeInt(u32, d[16..20], 12345, .big);
    try t.expectEqual(@as(u64, 12345), durOf(&mp4, "mp4").?);
}

test "MP3：Xing 帧数 / 恒定码率" {
    // MPEG-1 Layer III 128 kbps 44100 Hz 立体声：FF FB 90 00；Xing 在 4 + 32 处
    var x = @as([600]u8, @splat(0));
    @memcpy(x[0..4], "\xff\xfb\x90\x00");
    @memcpy(x[36..40], "Xing");
    std.mem.writeInt(u32, x[40..44], 1, .big);
    std.mem.writeInt(u32, x[44..48], 383, .big); // 383 帧 * 1152 / 44100 ≈ 10.005 秒
    try t.expectEqual(@as(u64, 383 * 1152 * 1000 / 44100), durOf(&x, "mp3").?);
    // 前面带 ID3v2（大小 20），没有 Xing：按 128 kbps 算 16000 字节 = 1 秒
    var c = @as([30 + 16000]u8, @splat(0));
    @memcpy(c[0..10], "ID3\x03\x00\x00\x00\x00\x00\x14");
    @memcpy(c[30..34], "\xff\xfb\x90\x00");
    try t.expectEqual(@as(u64, 1000), durOf(&c, "mp3").?);
}

test "格式化" {
    var b: [40]u16 = undefined;
    try t.expectEqualSlices(u16, std.unicode.utf8ToUtf16LeStringLiteral("1920 × 1080"), formatSize(&b, .{ .w = 1920, .h = 1080 }));
    try t.expectEqualSlices(u16, std.unicode.utf8ToUtf16LeStringLiteral("01:02:05"), formatDuration(&b, 3725_000));
    try t.expectEqualSlices(u16, std.unicode.utf8ToUtf16LeStringLiteral("00:00:01"), formatDuration(&b, 10));
}
