//! 精简右键菜单从系统完整菜单里留哪些项。
//!
//! Win11 资源管理器的精简菜单：打开方式、编辑、打印、以管理员身份运行、固定到“开始”/快速访问、共享、
//! 压缩、在终端中打开、各软件加的命令……；剪切 / 复制 / 重命名 / 删除 / 属性 / 复制文件地址是自己画的固定项，
//! “发送到”“授予访问权限”“包含到库中”“投射到设备”“还原以前的版本”“创建快捷方式”只在“显示更多选项”里。
//! 打包应用（MSIX）注册的 IExplorerCommand 只出现在资源管理器自己的新菜单里，系统的 IContextMenu 不给，
//! 拿不到；作为补偿，第三方用老接口（IContextMenu / 注册表动词）加的命令这里都留着。
//!
//! 判断优先看规范动词（和语言无关）；没有动词的子菜单只能按显示的文字认，中英文都列上。

const std = @import("std");

/// 我们自己的固定项已经有了（或打开要走自己的路径），系统菜单里的同名项去掉。
const own_verbs = [_][]const u8{
    "open",       "opennewwindow", "opennewprocess", "opennewtab", "explore", "find",
    "cut",        "copy",          "paste",          "delete",     "rename",  "properties",
    "copyaspath", "link",
};

/// 只在“显示更多选项”里出现的系统子菜单 / 命令（没有动词时按文字认；去掉了 & 加速键）。
const legacy_labels = [_][]const u8{
    "发送到",
    "Send to",
    "授予访问权限",
    "Give access to",
    "包含到库中",
    "Include in library",
    "投射到设备",
    "Cast to device",
    "还原以前的版本",
    "Restore previous versions",
    "创建快捷方式",
    "Create shortcut",
};

fn eqlAsciiIgnoreCase16(a: []const u16, b: []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| {
        if (x > 0x7F or std.ascii.toLower(@intCast(x)) != std.ascii.toLower(y)) return false;
    }
    return true;
}

/// 去掉加速键标记：“发送到(&N)” → “发送到”，“Se&nd to” → “Send to”。写进 out 返回。
pub fn plainLabel(label: []const u16, out: []u16) []const u16 {
    var n: usize = 0;
    var i: usize = 0;
    while (i < label.len and n < out.len) : (i += 1) {
        const c = label[i];
        if (c == '(' and i + 3 < label.len and label[i + 1] == '&' and label[i + 3] == ')') {
            i += 3;
            continue;
        }
        if (c == '&') {
            if (i + 1 < label.len and label[i + 1] == '&') {
                out[n] = '&';
                n += 1;
                i += 1;
            }
            continue;
        }
        if (c == '\t') break; // 后面是快捷键提示
        out[n] = c;
        n += 1;
    }
    while (n > 0 and (out[n - 1] == ' ' or out[n - 1] == 0x2026 or out[n - 1] == '.')) n -= 1;
    return out[0..n];
}

fn eqlLabel(a: []const u16, b: []const u8) bool {
    var buf: [64]u16 = undefined;
    const n = std.unicode.utf8ToUtf16Le(&buf, b) catch return false;
    return std.mem.eql(u16, a, buf[0..n]) or eqlAsciiIgnoreCase16(a, b);
}

/// 系统菜单里的这一项在精简菜单里留不留。verb：叶子项的规范动词（取不到为 null）；label：显示的文字。
pub fn keep(verb: ?[]const u16, label: []const u16) bool {
    if (verb) |v| {
        for (own_verbs) |o| if (eqlAsciiIgnoreCase16(v, o)) return false;
    }
    var buf: [128]u16 = undefined;
    const plain = plainLabel(label, &buf);
    if (plain.len == 0) return true; // 扩展自己画的项（owner-draw）没有文字，认不出来就留着
    for (legacy_labels) |l| if (eqlLabel(plain, l)) return false;
    return true;
}

/// 精简菜单里自己的固定项用掉的加速键（打开 O、新标签页 T、剪切 X、复制 C、重命名 R、删除 D、
/// 复制文件地址 A、属性 P、显示更多选项 S）。
pub const own_accels = "OTXCRDAPS";

/// 系统菜单项的加速键和固定项撞了：返回去掉加速键后的文字（写进 out），没撞返回 null。
/// 撞了的话按一个键只会在几项之间轮着选中、不执行，固定项（尤其“显示更多选项”）就按不出来了。
pub fn dropClashingAccel(label: []const u16, out: []u16) ?[]const u16 {
    var i: usize = 0;
    while (i + 1 < label.len) : (i += 1) {
        if (label[i] != '&') continue;
        if (label[i + 1] == '&') {
            i += 1;
            continue;
        }
        const c = label[i + 1];
        if (c > 0x7F or std.mem.indexOfScalar(u8, own_accels, std.ascii.toUpper(@intCast(c))) == null) return null;
        // “文字(&X)”整段去掉，“Te&xt”只去掉 &
        const paren = i > 0 and label[i - 1] == '(' and i + 2 < label.len and label[i + 2] == ')';
        const cut_from = if (paren) i - 1 else i;
        const cut_to = if (paren) i + 3 else i + 1;
        const n = label.len - (cut_to - cut_from);
        if (n > out.len) return null;
        @memcpy(out[0..cut_from], label[0..cut_from]);
        @memcpy(out[cut_from..n], label[cut_to..]);
        return out[0..n];
    }
    return null;
}

const L = std.unicode.utf8ToUtf16LeStringLiteral;

test "和固定项撞了的加速键去掉" {
    var buf: [64]u16 = undefined;
    try std.testing.expectEqualSlices(u16, L("共享..."), dropClashingAccel(L("共享(&S)..."), &buf).?);
    try std.testing.expectEqualSlices(u16, L("Share"), dropClashingAccel(L("&Share"), &buf).?);
    try std.testing.expect(dropClashingAccel(L("打开方式(&H)"), &buf) == null);
    try std.testing.expect(dropClashingAccel(L("7-Zip"), &buf) == null);
    try std.testing.expect(dropClashingAccel(L("A&&B"), &buf) == null);
}

test "精简菜单：去掉已有的固定项和只在“更多选项”里的系统项，第三方命令留下" {
    try std.testing.expect(!keep(L("open"), L("打开(&O)")));
    try std.testing.expect(!keep(L("Delete"), L("删除(&D)")));
    try std.testing.expect(!keep(L("copyaspath"), L("复制文件地址(&A)")));
    try std.testing.expect(!keep(null, L("发送到(&N)")));
    try std.testing.expect(!keep(null, L("Se&nd to")));
    try std.testing.expect(!keep(null, L("授予访问权限(&G)")));
    try std.testing.expect(!keep(null, L("还原以前的版本(&V)")));
    try std.testing.expect(keep(L("openas"), L("打开方式(&H)...")));
    try std.testing.expect(keep(L("pintostartscreen"), L("固定到\"开始\"屏幕")));
    try std.testing.expect(keep(L("Windows.ModernShare"), L("共享")));
    try std.testing.expect(keep(null, L("7-Zip")));
    try std.testing.expect(keep(L("VSCode"), L("通过 Code 打开")));
    try std.testing.expect(keep(null, L("")));
}

test "去掉加速键" {
    var buf: [64]u16 = undefined;
    try std.testing.expectEqualSlices(u16, L("发送到"), plainLabel(L("发送到(&N)"), &buf));
    try std.testing.expectEqualSlices(u16, L("Send to"), plainLabel(L("Se&nd to"), &buf));
    try std.testing.expectEqualSlices(u16, L("打开方式"), plainLabel(L("打开方式(&H)..."), &buf));
    try std.testing.expectEqualSlices(u16, L("A&B"), plainLabel(L("A&&B"), &buf));
}
