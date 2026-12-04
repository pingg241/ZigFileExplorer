//! Office 文档（Word / Excel / PowerPoint 的 .docx .xlsx .pptx，OpenDocument 的 .odt .ods .odp）的内容搜索。
//!
//! 这几种都是 zip 包着 XML，字直接存在 XML 里，所以不用 IFilter（Windows 自带的 Office 筛选器
//! 只认老的 .doc .xls .ppt）：解开存正文的那几个 XML，去掉标签、还原 &amp; 这类实体，
//! 在剩下的文字（UTF-8）里找。Word 常把一个词拆在几个 <w:t> 里，去标签以后正好接上；
//! 段落、单元格之间补一个换行，免得前一段的结尾和后一段的开头拼成一个词。
//! 只处理字节，在 Linux 上做单元测试；读文件在 platform/win/contentsearch.zig。

const std = @import("std");
const zip = @import("zip.zig");
const contentmatch = @import("contentmatch.zig");

/// 这个扩展名（不带点，小写比较）是不是 zip + XML 的文档。
pub fn isZipXml(ext: []const u8) bool {
    const exts = [_][]const u8{ "docx", "docm", "dotx", "dotm", "xlsx", "xlsm", "xltx", "xltm", "pptx", "pptm", "potx", "ppsx", "odt", "ods", "odp", "ott", "ots", "otp" };
    for (exts) |e| if (std.ascii.eqlIgnoreCase(ext, e)) return true;
    return false;
}

/// 存正文的部件：Word 的正文、页眉页脚、脚注尾注、批注；Excel 的共享字符串和各工作表（数字、内联字符串）；
/// PowerPoint 的幻灯片和备注；OpenDocument 的 content.xml；还有文档属性（标题、作者等）。
pub fn wantPart(name: []const u8) bool {
    const exact = [_][]const u8{ "word/document.xml", "word/footnotes.xml", "word/endnotes.xml", "word/comments.xml", "xl/sharedStrings.xml", "content.xml", "docProps/core.xml", "meta.xml" };
    for (exact) |e| if (std.mem.eql(u8, name, e)) return true;
    const prefixed = [_][]const u8{ "word/header", "word/footer", "xl/worksheets/sheet", "ppt/slides/slide", "ppt/notesSlides/notesSlide" };
    for (prefixed) |p| {
        if (std.mem.startsWith(u8, name, p) and std.mem.endsWith(u8, name, ".xml") and std.mem.indexOfScalar(u8, name[p.len..], '/') == null) return true;
    }
    return false;
}

/// 标签结束一段文字的：段落、表格单元格、换行、制表、Excel 的字符串项和单元格。
fn breaks(tag: []const u8) bool {
    var t = tag;
    if (t.len > 0 and t[0] == '/') t = t[1..];
    var end: usize = 0;
    while (end < t.len and t[end] != ' ' and t[end] != '/' and t[end] != '\t' and t[end] != '\r' and t[end] != '\n') end += 1;
    const qname = t[0..end];
    const local = if (std.mem.lastIndexOfScalar(u8, qname, ':')) |c| qname[c + 1 ..] else qname;
    const names = [_][]const u8{ "p", "tc", "br", "tab", "si", "c", "h", "cr", "line-break", "table-cell", "title", "creator", "subject", "description", "keywords" };
    for (names) |n| if (std.mem.eql(u8, local, n)) return true;
    return false;
}

/// XML → 文字：去掉标签（成段的地方补换行）、注释、CDATA 原样保留、实体还原。追加到 `out`。
pub fn xmlText(gpa: std.mem.Allocator, xml: []const u8, out: *std.ArrayList(u8)) !void {
    var i: usize = 0;
    while (i < xml.len) {
        const c = xml[i];
        if (c == '<') {
            if (std.mem.startsWith(u8, xml[i..], "<!--")) {
                const e = std.mem.indexOfPos(u8, xml, i + 4, "-->") orelse return;
                i = e + 3;
                continue;
            }
            if (std.mem.startsWith(u8, xml[i..], "<![CDATA[")) {
                const e = std.mem.indexOfPos(u8, xml, i + 9, "]]>") orelse return;
                try out.appendSlice(gpa, xml[i + 9 .. e]);
                i = e + 3;
                continue;
            }
            const e = std.mem.indexOfScalarPos(u8, xml, i + 1, '>') orelse return;
            if (breaks(xml[i + 1 .. e])) try out.append(gpa, '\n');
            i = e + 1;
            continue;
        }
        if (c == '&') {
            if (std.mem.indexOfScalarPos(u8, xml, i + 1, ';')) |semi| {
                if (semi - i <= 12) {
                    if (entity(xml[i + 1 .. semi])) |cp| {
                        var b: [4]u8 = undefined;
                        const n = std.unicode.utf8Encode(cp, &b) catch 0;
                        try out.appendSlice(gpa, b[0..n]);
                        i = semi + 1;
                        continue;
                    }
                }
            }
        }
        // 一段普通文字整个拷过去
        const next = std.mem.indexOfAnyPos(u8, xml, i, "<&") orelse xml.len;
        try out.appendSlice(gpa, xml[i..@max(next, i + 1)]);
        i = @max(next, i + 1);
    }
}

fn entity(name: []const u8) ?u21 {
    if (std.mem.eql(u8, name, "amp")) return '&';
    if (std.mem.eql(u8, name, "lt")) return '<';
    if (std.mem.eql(u8, name, "gt")) return '>';
    if (std.mem.eql(u8, name, "quot")) return '"';
    if (std.mem.eql(u8, name, "apos")) return '\'';
    if (name.len >= 2 and name[0] == '#') {
        const v = if (name[1] == 'x' or name[1] == 'X')
            std.fmt.parseInt(u21, name[2..], 16)
        else
            std.fmt.parseInt(u21, name[1..], 10);
        const cp = v catch return null;
        if (cp > 0x10FFFF or (cp >= 0xD800 and cp <= 0xDFFF)) return null;
        return cp;
    }
    return null;
}

/// 一个部件解开后最多这么大（再大的多半不是正文，跳过）。
const max_part: u64 = 64 << 20;

/// 整个文件的字节（zip）里，正文部件的文字有没有 `nd`。不是合法 zip 返回 null（调用方按普通文件读）。
pub fn contains(gpa: std.mem.Allocator, bytes: []const u8, nd: *const contentmatch.Needles) ?bool {
    const a = zip.Archive.open(bytes) catch return null;
    var it = a.iterator();
    var raw: std.Io.Writer.Allocating = .init(gpa);
    defer raw.deinit();
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(gpa);
    var scratch: zip.Scratch = .{ .gpa = gpa };
    defer scratch.deinit();
    while (it.next() catch return false) |e| {
        if (e.isDir() or e.size > max_part or !wantPart(e.name)) continue;
        raw.clearRetainingCapacity();
        zip.extractWith(bytes, e, &raw.writer, &scratch) catch continue;
        text.clearRetainingCapacity();
        xmlText(gpa, raw.written(), &text) catch return false;
        if (nd.findIn(text.items)) return true;
    }
    return false;
}

test wantPart {
    try std.testing.expect(wantPart("word/document.xml"));
    try std.testing.expect(wantPart("word/header2.xml"));
    try std.testing.expect(wantPart("ppt/slides/slide12.xml"));
    try std.testing.expect(!wantPart("ppt/slides/_rels/slide1.xml.rels"));
    try std.testing.expect(wantPart("xl/worksheets/sheet3.xml"));
    try std.testing.expect(!wantPart("word/styles.xml"));
    try std.testing.expect(wantPart("content.xml"));
}

test xmlText {
    const gpa = std.testing.allocator;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    try xmlText(gpa, "<w:p><w:r><w:t>Hel</w:t></w:r><w:r><w:t xml:space=\"preserve\">lo &amp; &#x4F60;&#22909;</w:t></w:r></w:p><w:p><w:t>next</w:t></w:p><!-- x<y --><a><![CDATA[<raw>]]></a>", &out);
    try std.testing.expectEqualStrings("\nHello & 你好\n\nnext\n<raw>", out.items);
}

test contains {
    const gpa = std.testing.allocator;
    // 手搭一个只有 word/document.xml（不压缩）的 zip
    const xml = "<w:document><w:body><w:p><w:r><w:t>季度</w:t></w:r><w:r><w:t>报告 Budget</w:t></w:r></w:p></w:body></w:document>";
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(gpa);
    const ne: zip.NewEntry = .{ .name = "word/document.xml", .method = 0, .crc = @import("crc32.zig").Crc32.hash(xml), .csize = xml.len, .size = xml.len, .offset = 0, .dos = 0 };
    var hdr: [512]u8 = undefined;
    try buf.appendSlice(gpa, zip.writeLocalHeader(&hdr, ne));
    try buf.appendSlice(gpa, xml);
    const cd = buf.items.len;
    try zip.appendCentral(gpa, &buf, ne);
    try zip.appendEnd(gpa, &buf, 1, cd, buf.items.len - cd);
    const L = std.unicode.utf8ToUtf16LeStringLiteral;
    var nd: contentmatch.Needles = .init(L("季度报告"), "");
    try std.testing.expectEqual(@as(?bool, true), contains(gpa, buf.items, &nd));
    nd = .init(L("budget"), "");
    try std.testing.expectEqual(@as(?bool, true), contains(gpa, buf.items, &nd));
    nd = .init(L("missing"), "");
    try std.testing.expectEqual(@as(?bool, false), contains(gpa, buf.items, &nd));
    try std.testing.expectEqual(@as(?bool, null), contains(gpa, "not a zip", &nd));
}
