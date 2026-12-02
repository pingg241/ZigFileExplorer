//! 预览窗格用：判断一段文件开头是不是文本、是什么编码，并转成 UTF-16（DirectWrite 要的）。
//!
//! 和记事本的判断顺序一样：先看 BOM（UTF-8 / UTF-16LE / UTF-16BE），没有 BOM 再看像不像不带 BOM 的
//! UTF-16（ASCII 字符的高字节全是 0），再看是不是合法的 UTF-8，都不是就当作系统 ANSI 代码页
//! （中文系统上是 GBK，由调用方用 MultiByteToWideChar 转）。含 NUL 或大量控制字符的当作二进制。

const std = @import("std");

pub const Encoding = enum {
    utf8,
    utf16le,
    utf16be,
    /// 系统代码页（调用方负责转换）
    ansi,

    pub fn label(e: Encoding, bom: bool) []const u8 {
        return switch (e) {
            .utf8 => if (bom) "UTF-8 (BOM)" else "UTF-8",
            .utf16le => "UTF-16 LE",
            .utf16be => "UTF-16 BE",
            .ansi => "ANSI",
        };
    }
};

pub const Sniff = union(enum) {
    binary,
    /// `start`：跳过 BOM 后正文开始的字节偏移
    text: struct { enc: Encoding, start: usize, bom: bool },
};

/// `complete`：`bytes` 是不是整个文件（不是的话末尾可能截断了半个字符，判断时忽略）。
pub fn sniff(bytes: []const u8, complete: bool) Sniff {
    if (std.mem.startsWith(u8, bytes, "\xEF\xBB\xBF")) return .{ .text = .{ .enc = .utf8, .start = 3, .bom = true } };
    if (std.mem.startsWith(u8, bytes, "\xFF\xFE")) return .{ .text = .{ .enc = .utf16le, .start = 2, .bom = true } };
    if (std.mem.startsWith(u8, bytes, "\xFE\xFF")) return .{ .text = .{ .enc = .utf16be, .start = 2, .bom = true } };
    if (looksUtf16(bytes)) |e| return .{ .text = .{ .enc = e, .start = 0, .bom = false } };

    // 只看前 8 KiB 的控制字符比例（够判断了，也不用扫完 64 KiB）
    const head = bytes[0..@min(bytes.len, 8192)];
    var ctrl: usize = 0;
    for (head) |c| {
        if (c == 0) return .binary;
        if (c < 0x20 and c != '\t' and c != '\n' and c != '\r' and c != 0x0C and c != 0x1B) ctrl += 1;
    }
    if (ctrl * 20 > head.len) return .binary; // 超过 5%
    const body = if (complete) bytes else trimPartialUtf8(bytes);
    const enc: Encoding = if (std.unicode.utf8ValidateSlice(body)) .utf8 else .ansi;
    return .{ .text = .{ .enc = enc, .start = 0, .bom = false } };
}

/// 不带 BOM 的 UTF-16：英文为主的文本每两个字节里有一个是 0，而且总在同一边。
fn looksUtf16(bytes: []const u8) ?Encoding {
    const n = @min(bytes.len, 4096) / 2;
    if (n < 8) return null;
    var even_zero: usize = 0;
    var odd_zero: usize = 0;
    for (0..n) |i| {
        if (bytes[2 * i] == 0) even_zero += 1;
        if (bytes[2 * i + 1] == 0) odd_zero += 1;
    }
    if (odd_zero * 10 > n * 4 and even_zero * 20 < n) return .utf16le;
    if (even_zero * 10 > n * 4 and odd_zero * 20 < n) return .utf16be;
    return null;
}

/// 去掉末尾被截断的不完整 UTF-8 序列（最多 3 个字节）。
pub fn trimPartialUtf8(bytes: []const u8) []const u8 {
    var i = bytes.len;
    var back: usize = 0;
    while (i > 0 and back < 4) : (back += 1) {
        i -= 1;
        const c = bytes[i];
        if (c < 0x80) return bytes; // ASCII 结尾，完整
        if (c >= 0xC0) {
            const need: usize = if (c >= 0xF0) 4 else if (c >= 0xE0) 3 else 2;
            return if (bytes.len - i >= need) bytes else bytes[0..i];
        }
    }
    return bytes;
}

/// UTF-8 / UTF-16 转成 UTF-16LE（ANSI 由调用方转）。`complete` 同上。
pub fn decodeUnicode(gpa: std.mem.Allocator, bytes: []const u8, enc: Encoding, complete: bool) ![]u16 {
    switch (enc) {
        .utf8 => {
            const body = if (complete) bytes else trimPartialUtf8(bytes);
            return std.unicode.utf8ToUtf16LeAlloc(gpa, body) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                // 判断时只看了前面，后面不合法：把不合法的字节换成 U+FFFD 再转
                error.InvalidUtf8 => return lossyUtf8(gpa, body),
            };
        },
        .utf16le, .utf16be => {
            var n = bytes.len / 2;
            const out = try gpa.alloc(u16, n);
            for (0..n) |i| {
                const lo = bytes[2 * i];
                const hi = bytes[2 * i + 1];
                out[i] = if (enc == .utf16le) @as(u16, hi) << 8 | lo else @as(u16, lo) << 8 | hi;
            }
            // 截断在代理对中间：去掉落单的高代理
            if (!complete and n > 0 and out[n - 1] >= 0xD800 and out[n - 1] < 0xDC00) n -= 1;
            return gpa.realloc(out, n) catch out[0..n];
        },
        .ansi => unreachable,
    }
}

fn lossyUtf8(gpa: std.mem.Allocator, bytes: []const u8) ![]u16 {
    var out: std.ArrayList(u16) = try .initCapacity(gpa, bytes.len);
    errdefer out.deinit(gpa);
    var i: usize = 0;
    while (i < bytes.len) {
        const len = std.unicode.utf8ByteSequenceLength(bytes[i]) catch {
            out.appendAssumeCapacity(0xFFFD);
            i += 1;
            continue;
        };
        if (i + len > bytes.len) {
            out.appendAssumeCapacity(0xFFFD);
            break;
        }
        const cp = std.unicode.utf8Decode(bytes[i..][0..len]) catch {
            out.appendAssumeCapacity(0xFFFD);
            i += 1;
            continue;
        };
        if (cp >= 0x10000) {
            const v = cp - 0x10000;
            out.appendAssumeCapacity(@intCast(0xD800 + (v >> 10)));
            out.appendAssumeCapacity(@intCast(0xDC00 + (v & 0x3FF)));
        } else out.appendAssumeCapacity(@intCast(cp));
        i += len;
    }
    return out.toOwnedSlice(gpa);
}

const t = std.testing;

test "BOM" {
    try t.expectEqual(Encoding.utf8, sniff("\xEF\xBB\xBFhi", true).text.enc);
    try t.expectEqual(@as(usize, 2), sniff("\xFF\xFEh\x00", true).text.start);
    try t.expectEqual(Encoding.utf16be, sniff("\xFE\xFF\x00h", true).text.enc);
}

test "utf-8, ansi, binary" {
    try t.expectEqual(Encoding.utf8, sniff("hello 世界\r\n", true).text.enc);
    // GBK 的“中文”
    try t.expectEqual(Encoding.ansi, sniff("\xD6\xD0\xCE\xC4", true).text.enc);
    try t.expect(sniff("PK\x03\x04\x00\x00", true) == .binary);
    try t.expect(sniff("\x01\x02\x03\x04abc", true) == .binary);
    // 截断在“界”（E7 95 8C）中间：不完整时仍判为 UTF-8，完整时不是
    try t.expectEqual(Encoding.utf8, sniff("hello \xE4\xB8\x96\xE7\x95", false).text.enc);
    try t.expectEqual(Encoding.ansi, sniff("hello \xE4\xB8\x96\xE7\x95", true).text.enc);
}

test "utf-16 without BOM" {
    const le = "h\x00e\x00l\x00l\x00o\x00 \x00w\x00o\x00r\x00l\x00d\x00";
    try t.expectEqual(Encoding.utf16le, sniff(le, true).text.enc);
    const s = try decodeUnicode(t.allocator, le, .utf16le, true);
    defer t.allocator.free(s);
    try t.expectEqualSlices(u16, std.unicode.utf8ToUtf16LeStringLiteral("hello world"), s);
}

test "decode truncated" {
    const s = try decodeUnicode(t.allocator, "a\xE4\xB8", .utf8, false);
    defer t.allocator.free(s);
    try t.expectEqualSlices(u16, &.{'a'}, s);
    const s2 = try decodeUnicode(t.allocator, "a\xFFb", .utf8, true);
    defer t.allocator.free(s2);
    try t.expectEqualSlices(u16, &.{ 'a', 0xFFFD, 'b' }, s2);
}
