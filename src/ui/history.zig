//! 后退 / 前进按钮上点右键：最近位置列表（资源管理器的“最近的位置”下拉）。
//! 从上到下：能前进到的位置（最远的在最上面）、当前位置（打勾）、能后退到的位置（最近的在上面），
//! 每个方向最多列 16 个。点哪个就一步跳过去，中间经过的位置照样留在历史里。

const std = @import("std");
const i18n = @import("core").i18n;
const win32 = @import("../platform/win/win32.zig");
const App = @import("App.zig");
const wsl = @import("../platform/win/wsl.zig");

const L = std.unicode.utf8ToUtf16LeStringLiteral;
const max_each = 16;
const id_forward = 1000;
const id_back = 2000;

/// 菜单里显示的名字：最后一段（“C:\Users\a” → “a”，“C:\” → “C:\”，此电脑是空路径）。
pub fn label(p: []const u16) []const u16 {
    if (p.len == 0) return i18n.T("此电脑");
    if (wsl.isRoot(p)) return wsl.label;
    if (@import("sftpview.zig").isSftpPath(p)) return @import("sftpview.zig").title(p);
    const trimmed = if (p.len > 3 and p[p.len - 1] == '\\') p[0 .. p.len - 1] else p;
    // 没有反斜杠的是虚拟位置（回收站、主文件夹……）：英文界面显示英文名
    const cut = std.mem.lastIndexOfScalar(u16, trimmed, '\\') orelse return i18n.tr16(trimmed);
    if (cut + 1 == trimmed.len) return trimmed; // “C:\”
    // “\\server”只有开头两个反斜杠：整个显示
    if (cut == 1 and trimmed.len > 2 and trimmed[0] == '\\') return trimmed;
    return trimmed[cut + 1 ..];
}

pub fn menu(self: *App, pt: win32.POINT) void {
    if (self.back.items.len == 0 and self.forward.items.len == 0) return;
    const m = win32.CreatePopupMenu() orelse return;
    defer _ = win32.DestroyMenu(m);
    var text: [300]u16 = undefined;
    const nf = @min(self.forward.items.len, max_each);
    // forward 栈顶是下一个；最远的放最上面
    var k: usize = nf;
    while (k > 0) {
        k -= 1;
        const p = self.forward.items[self.forward.items.len - 1 - k];
        _ = win32.AppendMenuW(m, win32.MF_STRING, id_forward + k, z(&text, label(p)));
    }
    _ = win32.AppendMenuW(m, win32.MF_STRING | win32.MF_CHECKED, 1, z(&text, label(self.path.items)));
    const nb = @min(self.back.items.len, max_each);
    for (0..nb) |i| {
        const p = self.back.items[self.back.items.len - 1 - i];
        _ = win32.AppendMenuW(m, win32.MF_STRING, id_back + i, z(&text, label(p)));
    }
    const cmd = win32.TrackPopupMenuEx(m, win32.TPM_RETURNCMD | win32.TPM_RIGHTBUTTON, pt.x, pt.y, self.hwnd, null);
    if (cmd >= id_back and cmd < id_back + max_each) {
        jump(self, .back, @intCast(cmd - id_back + 1)) catch |e| self.report(e);
    } else if (cmd >= id_forward and cmd < id_forward + max_each) {
        jump(self, .forward, @intCast(cmd - id_forward + 1)) catch |e| self.report(e);
    }
}

fn z(buf: *[300]u16, s: []const u16) [*:0]const u16 {
    const n = @min(s.len, buf.len - 1);
    @memcpy(buf[0..n], s[0..n]);
    buf[n] = 0;
    return buf[0..n :0];
}

/// 往 `dir` 方向一次走 `steps` 步：经过的位置（连同当前位置）挪到另一个方向的栈里，只导航一次。
pub fn jump(self: *App, dir: enum { back, forward }, steps: usize) !void {
    const from = if (dir == .back) &self.back else &self.forward;
    const to = if (dir == .back) &self.forward else &self.back;
    if (steps == 0 or steps > from.items.len) return;
    try to.ensureUnusedCapacity(self.gpa, steps);
    to.appendAssumeCapacity(try self.gpa.dupe(u16, self.path.items));
    for (0..steps - 1) |_| to.appendAssumeCapacity(from.pop().?);
    const target = from.pop().?;
    defer self.gpa.free(target);
    try self.navigate(target, .no_history);
}

test "历史菜单的名字" {
    try std.testing.expectEqualSlices(u16, L("a"), label(L("C:\\Users\\a")));
    try std.testing.expectEqualSlices(u16, L("a"), label(L("C:\\Users\\a\\")));
    try std.testing.expectEqualSlices(u16, L("C:\\"), label(L("C:\\")));
    try std.testing.expectEqualSlices(u16, L("此电脑"), label(L("")));
    try std.testing.expectEqualSlices(u16, L("\\\\srv"), label(L("\\\\srv")));
    try std.testing.expectEqualSlices(u16, L("share"), label(L("\\\\srv\\share")));
    try std.testing.expectEqualSlices(u16, L("最近使用的文件"), label(L("最近使用的文件")));
}
