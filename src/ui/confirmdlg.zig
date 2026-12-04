//! 删除确认框：自己画在窗口里（跟着浅色 / 深色主题），样子照 Windows 11 的 ContentDialog：
//! 圆角卡片、20 DIP 半粗标题、正文、底部一条浅色按钮区，“是(Y)”用强调色。
//! 只删一项时和资源管理器的删除确认一样列出它：缩略图或大图标、名称、类型、大小、修改日期；
//! 多项时是第一项的图标加个数角标，下面写一共几个文件、几个文件夹、多大。
//!
//! 调用方要同步的回答（是 / 否），所以 ask() 里跑一个嵌套的消息循环（MessageBox 也是这样），
//! 对话框开着时窗口的鼠标、键盘输入都先到 onMessage，其余部分不响应；
//! Y / Enter（焦点在“是”）确认，N / Esc / 关闭窗口取消，Tab、←、→ 换焦点。
//!
//! 文字照资源管理器的删除确认（“删除文件”“删除多个项目”“确实要永久删除此文件吗？”……）。

const std = @import("std");
const core = @import("core");
const i18n = core.i18n;
const win32 = @import("../platform/win/win32.zig");
const d2d = @import("../platform/win/d2d.zig");
const App = @import("App.zig");
const theme = @import("theme.zig");
const binview = @import("binview.zig");

const L = std.unicode.utf8ToUtf16LeStringLiteral;

pub const Spec = struct {
    title: []const u16,
    question: []const u16,
    /// 问题下面一行次要文字（“此操作无法撤销。”），可以为空
    note: []const u16 = &.{},
    /// 只删一项时它在列表里的下标：列出图标和详细信息
    idx: ?u32 = null,
    /// 一共几项（多项时显示）
    count: usize = 1,
    /// 多项时显示图标用的那一项（选中的第一项）
    first: ?u32 = null,
    /// 默认按钮（Enter）是不是“是”
    default_yes: bool = true,
    /// 日期那一行写什么（回收站里是删除日期）
    date_label: []const u16 = i18n.T("修改日期："),
};

const Button = enum(u1) { yes, no };

const State = struct {
    active: bool = false,
    answer: bool = false,
    focus: Button = .yes,
    hover: ?Button = null,
    press: ?Button = null,
    spec: Spec = .{ .title = &.{}, .question = &.{} },
    title_buf: [64]u16 = undefined,
    question_buf: [200]u16 = undefined,
    note_buf: [80]u16 = undefined,
    label_buf: [16]u16 = undefined,
};

var st: State = .{};

pub fn active() bool {
    return st.active;
}

fn keep(buf: []u16, s: []const u16) []const u16 {
    const n = @min(buf.len, s.len);
    @memcpy(buf[0..n], s[0..n]);
    return buf[0..n];
}

/// 弹出确认框，等用户回答。true = 是。
pub fn ask(self: *App, spec: Spec) bool {
    if (st.active) return false;
    st = .{};
    st.spec = spec;
    st.spec.title = keep(&st.title_buf, spec.title);
    st.spec.question = keep(&st.question_buf, spec.question);
    st.spec.note = keep(&st.note_buf, spec.note);
    st.spec.date_label = keep(&st.label_buf, spec.date_label);
    st.focus = if (spec.default_yes) .yes else .no;
    st.active = true;
    // 键盘焦点可能在地址栏、搜索框之类的子窗口里：拿回来，按键才到得了这里
    _ = win32.SetFocus(self.hwnd);
    self.invalidate();
    var msg: win32.MSG = undefined;
    while (st.active) {
        const r = win32.GetMessageW(&msg, null, 0, 0);
        if (r.toBool()) {
            _ = win32.TranslateMessage(&msg);
            _ = win32.DispatchMessageW(&msg);
        } else {
            // WM_QUIT：放回去让外层循环退出
            win32.PostQuitMessage(@intCast(msg.wParam));
            st.active = false;
            st.answer = false;
        }
    }
    self.invalidate();
    return st.answer;
}

fn finish(self: *App, yes: bool) void {
    st.active = false;
    st.answer = yes;
    self.invalidate();
}

// ---------------------------------------------------------------- 几何

const pad: f32 = 24;
const footer_h: f32 = 80;
const btn_h: f32 = 32;
const icon_box: f32 = 64;
const line_h: f32 = 20;
/// 单项时右边文字的总高：名称 + 类型、大小、日期三行
const item_text_h: f32 = 2 + line_h + 2 + 3 * line_h;

fn hasItem() bool {
    return st.spec.idx != null or st.spec.first != null;
}

fn dialogRect(self: *const App) d2d.RectF {
    const w = @min(448, self.width - 32);
    var h: f32 = pad + 28 + 12 + 40; // 标题 + 间距 + 问题（最多两行）
    if (st.spec.note.len > 0) h += 22;
    if (hasItem()) h += 16 + @max(icon_box, item_text_h);
    h += 20 + footer_h; // 内容和按钮区之间留白

    const cx = self.width / 2;
    const cy = self.height / 2;
    return .{ .left = cx - w / 2, .top = @max(8, cy - h / 2), .right = cx + w / 2, .bottom = @max(8, cy - h / 2) + h };
}

fn buttonRect(self: *const App, b: Button) d2d.RectF {
    const r = dialogRect(self);
    const w = (r.right - r.left - 2 * pad - 8) / 2;
    const top = r.bottom - footer_h / 2 - btn_h / 2;
    const left = r.left + pad + @as(f32, @floatFromInt(@backingInt(b))) * (w + 8);
    return .{ .left = left, .top = top, .right = left + w, .bottom = top + btn_h };
}

fn buttonAt(self: *const App, x: f32, y: f32) ?Button {
    for ([_]Button{ .yes, .no }) |b| {
        const r = buttonRect(self, b);
        if (x >= r.left and x < r.right and y >= r.top and y < r.bottom) return b;
    }
    return null;
}

// ---------------------------------------------------------------- 输入

/// 对话框开着时窗口的输入消息都先到这里；返回 true 表示吃掉了。
pub fn onMessage(self: *App, msg: u32, wp: win32.WPARAM, lp: win32.LPARAM) bool {
    if (!st.active) return false;
    switch (msg) {
        win32.WM_MOUSEMOVE => {
            const h = buttonAt(self, self.toDip(win32.xParam(lp)), self.toDip(win32.yParam(lp)));
            if (h != st.hover) {
                st.hover = h;
                self.invalidate();
            }
        },
        win32.WM_LBUTTONDOWN, win32.WM_LBUTTONDBLCLK => {
            st.press = buttonAt(self, self.toDip(win32.xParam(lp)), self.toDip(win32.yParam(lp)));
            if (st.press) |b| st.focus = b;
            self.invalidate();
        },
        win32.WM_LBUTTONUP => {
            const b = buttonAt(self, self.toDip(win32.xParam(lp)), self.toDip(win32.yParam(lp)));
            const pressed = st.press;
            st.press = null;
            self.invalidate();
            if (b != null and b == pressed) finish(self, b.? == .yes);
        },
        win32.WM_KEYDOWN, win32.WM_SYSKEYDOWN => switch (wp) {
            'Y' => finish(self, true),
            'N', win32.VK_ESCAPE => finish(self, false),
            win32.VK_RETURN, win32.VK_SPACE => finish(self, st.focus == .yes),
            win32.VK_TAB, win32.VK_LEFT, win32.VK_RIGHT => {
                st.focus = if (st.focus == .yes) .no else .yes;
                self.invalidate();
            },
            // Alt+F4 照常变成 WM_CLOSE（下面当作“否”）
            win32.VK_F4 => if (msg == win32.WM_SYSKEYDOWN) return false,
            else => {},
        },
        win32.WM_CLOSE => finish(self, false),
        win32.WM_RBUTTONDOWN, win32.WM_RBUTTONUP, win32.WM_MBUTTONDOWN, win32.WM_MBUTTONUP, win32.WM_CONTEXTMENU, win32.WM_MOUSEWHEEL, win32.WM_MOUSEHWHEEL, win32.WM_CHAR, win32.WM_SYSCHAR, win32.WM_KEYUP, win32.WM_XBUTTONDOWN, win32.WM_XBUTTONUP => {},
        else => return false,
    }
    return true;
}

// ---------------------------------------------------------------- 绘制

fn shadow(p: App.Painter, dark: bool, r: d2d.RectF, radius: f32) void {
    var k: f32 = 1;
    while (k <= 10) : (k += 1) {
        const a: f32 = if (dark) 0.07 else 0.022;
        p.fillRound(.{ .left = r.left - k, .top = r.top - k + 4, .right = r.right + k, .bottom = r.bottom + k + 4 }, radius + k, .{ .r = 0, .g = 0, .b = 0, .a = a });
    }
}

fn mix(a: d2d.ColorF, b: d2d.ColorF, t: f32) d2d.ColorF {
    return .{ .r = a.r + (b.r - a.r) * t, .g = a.g + (b.g - a.g) * t, .b = a.b + (b.b - a.b) * t, .a = 1 };
}

pub fn paint(self: *App, p: App.Painter) void {
    if (!st.active) return;
    const pal = self.pal;
    // 整个窗口压暗（ContentDialog 的遮罩）
    p.fill(.{ .left = 0, .top = 0, .right = self.width, .bottom = self.height }, .{ .r = 0, .g = 0, .b = 0, .a = if (pal.dark) 0.5 else 0.3 });
    const r = dialogRect(self);
    const radius: f32 = 8;
    shadow(p, pal.dark, r, radius);
    // 卡片：上面是内容区，下面一条按钮区（深色时内容区更亮一点，和 Win11 一样）
    const body_bg = if (pal.dark) d2d.ColorF.rgb(0x2B2B2B) else d2d.ColorF.rgb(0xFFFFFF);
    const foot_bg = if (pal.dark) d2d.ColorF.rgb(0x202020) else d2d.ColorF.rgb(0xF3F3F3);
    p.fillRound(r, radius, foot_bg);
    const foot_top = r.bottom - footer_h;
    p.fillRound(.{ .left = r.left, .top = r.top, .right = r.right, .bottom = foot_top + radius }, radius, body_bg);
    p.fill(.{ .left = r.left, .top = foot_top, .right = r.right, .bottom = foot_top + radius }, foot_bg);
    p.hline(r.left, r.right, foot_top + 0.5, if (pal.dark) d2d.ColorF.rgb(0x1C1C1C) else d2d.ColorF.rgb(0xE5E5E5));
    p.strokeRound(App.insetRect(r, 0.5), radius, if (pal.dark) d2d.ColorF.rgb(0x3D3D3D) else d2d.ColorF.rgb(0xD9D9D9), 1);

    const x = r.left + pad;
    const right = r.right - pad;
    var y = r.top + pad;
    p.text(st.spec.title, self.gfx.dlg_title, .{ .left = x, .top = y, .right = right, .bottom = y + 28 }, pal.text);
    y += 28 + 12;
    p.text(st.spec.question, self.gfx.dlg_body, .{ .left = x, .top = y, .right = right, .bottom = y + 40 }, pal.text);
    y += 40;
    if (st.spec.note.len > 0) {
        p.text(st.spec.note, self.gfx.dlg_body, .{ .left = x, .top = y, .right = right, .bottom = y + 22 }, pal.text2);
        y += 22;
    }
    if (hasItem()) {
        y += 16;
        paintItem(self, p, x, y, right);
    }

    // 按钮：“是”强调色填充（主按钮），“否”是普通按钮
    for ([_]Button{ .yes, .no }) |b| {
        const br = buttonRect(self, b);
        const hot = st.hover == b;
        const down = st.press == b and hot;
        if (b == .yes) {
            var c = pal.accent;
            if (down) c = mix(c, body_bg, 0.25) else if (hot) c = mix(c, body_bg, 0.12);
            p.fillRound(br, 4, c);
            const on_accent = if (pal.dark) d2d.ColorF.rgb(0x000000) else d2d.ColorF.rgb(0xFFFFFF);
            p.text(i18n.T("是(Y)"), self.gfx.hint, br, on_accent);
        } else {
            const base = if (pal.dark) d2d.ColorF.rgb(0x373737) else d2d.ColorF.rgb(0xFBFBFB);
            const c = if (down) (if (pal.dark) d2d.ColorF.rgb(0x2E2E2E) else d2d.ColorF.rgb(0xF0F0F0)) else if (hot) (if (pal.dark) d2d.ColorF.rgb(0x3C3C3C) else d2d.ColorF.rgb(0xF6F6F6)) else base;
            p.fillRound(br, 4, c);
            p.strokeRound(App.insetRect(br, 0.5), 4, if (pal.dark) d2d.ColorF.rgb(0x454545) else d2d.ColorF.rgb(0xD5D5D5), 1);
            p.text(i18n.T("否(N)"), self.gfx.hint, br, pal.text);
        }
        // 键盘焦点：Win11 的双线焦点框
        if (st.focus == b) {
            const o: d2d.RectF = .{ .left = br.left - 3, .top = br.top - 3, .right = br.right + 3, .bottom = br.bottom + 3 };
            p.strokeRound(o, 6, pal.text, 2);
        }
    }
}

/// 图标（或缩略图）在左，右边名称、类型、大小、日期；多项时是第一项的图标加个数角标和汇总。
fn paintItem(self: *App, p: App.Painter, x: f32, y: f32, right: f32) void {
    const pal = self.pal;
    const idx = st.spec.idx orelse st.spec.first orelse return;
    if (idx >= self.list.len()) return;
    const a = self.list.items.items(.attrs)[idx];
    const name = self.list.baseName(idx);
    drawIcon(self, p, idx, name, a, x, y);
    if (st.spec.idx == null and st.spec.count > 1) {
        // 个数角标：强调色圆点压在图标右下角
        var nb: [16]u16 = undefined;
        const n = fmt(&nb, "{d}", .{st.spec.count});
        const bw: f32 = @max(22, 10 + 7 * @as(f32, @floatFromInt(n.len)));
        const br: d2d.RectF = .{ .left = x + icon_box - bw + 4, .top = y + icon_box - 18, .right = x + icon_box + 4, .bottom = y + icon_box + 4 };
        p.fillRound(br, 11, pal.accent);
        p.text(n, self.gfx.text, .{ .left = br.left, .top = br.top, .right = br.right, .bottom = br.bottom }, if (pal.dark) d2d.ColorF.rgb(0x000000) else d2d.ColorF.rgb(0xFFFFFF));
    }

    const tx = x + icon_box + 16;
    var ty = y + 2;
    var buf: [200]u16 = undefined;
    if (st.spec.idx == null) {
        // 多项：“a.txt”等 5 项 / 3 个文件、2 个文件夹，共 1.2 MB
        p.text(fmt(&buf, "“{f}”等 {d} 项", .{ W(name), st.spec.count }), self.gfx.dlg_body, .{ .left = tx, .top = ty, .right = right, .bottom = ty + line_h }, pal.text);
        ty += line_h + 4;
        var files: usize = 0;
        var dirs: usize = 0;
        var bytes: u64 = 0;
        var it = self.selected.iterator(.{});
        while (it.next()) |i| {
            if (i >= self.list.len()) continue;
            if (self.list.items.items(.attrs)[i].DIRECTORY) {
                dirs += 1;
            } else {
                files += 1;
                bytes += self.list.items.items(.size)[i];
            }
        }
        var sb: [40]u16 = undefined;
        const size = core.format.sizeHuman(&sb, bytes);
        const line = if (dirs == 0)
            fmt(&buf, "{d} 个文件，共 {f}", .{ files, W(size) })
        else if (files == 0)
            fmt(&buf, "{d} 个文件夹", .{dirs})
        else
            fmt(&buf, "{d} 个文件、{d} 个文件夹（文件共 {f}）", .{ files, dirs, W(size) });
        p.text(line, self.gfx.text, .{ .left = tx, .top = ty, .right = right, .bottom = ty + line_h }, pal.text2);
        return;
    }
    p.text(self.displayName(name, a), self.gfx.dlg_body, .{ .left = tx, .top = ty, .right = right, .bottom = ty + line_h }, pal.text);
    ty += line_h + 2;
    labeled(self, p, tx, ty, right, i18n.T("类型："), self.type_names.get(name, a.DIRECTORY));
    ty += line_h;
    if (!a.DIRECTORY or self.dirSizeKnown(idx)) {
        var sb: [40]u16 = undefined;
        labeled(self, p, tx, ty, right, i18n.T("大小："), core.format.sizeHuman(&sb, self.list.items.items(.size)[idx]));
        ty += line_h;
    }
    const mtime = self.list.items.items(.mtime)[idx];
    if (mtime != 0) if (App.localDateTime(mtime)) |dt| {
        var db: [40]u16 = undefined;
        labeled(self, p, tx, ty, right, i18n.tr16(st.spec.date_label), core.format.dateTime(&db, dt));
    };
}

fn labeled(self: *App, p: App.Painter, x: f32, y: f32, right: f32, label: []const u16, value: []const u16) void {
    const lw: f32 = 70;
    p.text(label, self.gfx.text, .{ .left = x, .top = y, .right = x + lw, .bottom = y + line_h }, self.pal.text2);
    p.text(value, self.gfx.text, .{ .left = x + lw, .top = y, .right = right, .bottom = y + line_h }, self.pal.text2);
}

fn drawIcon(self: *App, p: App.Painter, idx: u32, name: []const u16, a: core.entries.Attributes, x: f32, y: f32) void {
    const scale = self.dpi / 96.0;
    const gen = self.gfx.target_gen;
    // 图片、视频、PDF 这些先试缩略图（和资源管理器的删除确认一样）
    if (!a.DIRECTORY and !binview.active(self) and self.icons_big.thumbWorth(name)) {
        var zb: [core.path.max_len + 1]u16 = undefined;
        if (self.fullPathZ(&zb, idx)) |full| {
            if (std.mem.lastIndexOfScalar(u16, full, '\\')) |cut| {
                const dir = if (cut == 2) full[0..3] else full[0..cut];
                if (self.icons_big.drawBox(p.rt, gen, scale, .{ .kind = .thumb, .id = full[cut + 1 ..], .dir = dir }, x, y, icon_box, 1)) return;
            }
        }
    }
    var ebuf: [core.filetype.icon_ext_max]u16 = undefined;
    const ask_ = self.iconAsk(self.list.name(idx), name, a, false, &ebuf);
    if (self.icons_big.drawBox(p.rt, gen, scale, ask_, x, y, icon_box, 1)) return;
    // 大图标还没取到：画个同样大小的占位（取到后会重画）
    bigPlaceholder(p, self.pal, a.DIRECTORY, theme.kindColor(core.filetype.classify(name)), x, y);
}

/// 64×64 的占位图标：文件是折角的纸，文件夹是带标签的夹子。
fn bigPlaceholder(p: App.Painter, pal: anytype, dir: bool, accent: ?d2d.ColorF, x: f32, y: f32) void {
    if (dir) {
        const body = d2d.ColorF.rgb(0xF2C14E);
        const back = d2d.ColorF.rgb(0xD9A12C);
        p.fillRound(.{ .left = x + 6, .top = y + 12, .right = x + 30, .bottom = y + 24 }, 3, back);
        p.fillRound(.{ .left = x + 6, .top = y + 16, .right = x + 58, .bottom = y + 54 }, 4, back);
        p.fillRound(.{ .left = x + 6, .top = y + 22, .right = x + 58, .bottom = y + 56 }, 4, body);
        return;
    }
    const paper = if (pal.dark) d2d.ColorF.rgb(0x3A3A3A) else d2d.ColorF.rgb(0xFFFFFF);
    const edge = if (pal.dark) d2d.ColorF.rgb(0x5C5C5C) else d2d.ColorF.rgb(0xBDBDBD);
    const page: d2d.RectF = .{ .left = x + 12, .top = y + 4, .right = x + 52, .bottom = y + 60 };
    p.fillRound(page, 3, paper);
    p.strokeRound(page, 3, edge, 1);
    // 折角
    p.fill(.{ .left = page.right - 12, .top = page.top, .right = page.right + 1, .bottom = page.top + 12 }, if (pal.dark) d2d.ColorF.rgb(0x2B2B2B) else d2d.ColorF.rgb(0xFFFFFF)); // 卡片底色
    p.fillRound(.{ .left = page.right - 12, .top = page.top, .right = page.right, .bottom = page.top + 12 }, 2, edge);
    // 几行“字”和一条类型色
    var ly = page.top + 22;
    while (ly < page.bottom - 8) : (ly += 7) p.fill(.{ .left = page.left + 8, .top = ly, .right = page.right - 8, .bottom = ly + 2 }, edge);
    if (accent) |c| p.fill(.{ .left = page.left + 8, .top = page.top + 12, .right = page.left + 22, .bottom = page.top + 16 }, c);
}

const W16 = struct {
    s: []const u16,
    pub fn format(self: W16, w: *std.Io.Writer) std.Io.Writer.Error!void {
        var it = std.unicode.Utf16LeIterator.init(self.s);
        while (it.nextCodepoint() catch null) |cp| {
            var b: [4]u8 = undefined;
            const n = std.unicode.utf8Encode(cp, &b) catch continue;
            try w.writeAll(b[0..n]);
        }
    }
};

fn W(s: []const u16) W16 {
    return .{ .s = s };
}

fn fmt(buf: []u16, comptime f: []const u8, args: anytype) []u16 {
    var b8: [600]u8 = undefined;
    const s = i18n.bufPrint(&b8, f, args) catch return buf[0..0];
    const n = std.unicode.utf8ToUtf16Le(buf, s) catch return buf[0..0];
    return buf[0..n];
}

/// 删除前的确认（Delete 删到回收站 / Shift+Delete 永久删除 / 回收站里删除），对象是当前选中的项目。
/// `count` 是真正要删的个数（选中项里不能删的已经去掉了）。
pub fn askDelete(self: *App, count: usize, permanent: bool) bool {
    if (count == 0) return false;
    var first: ?u32 = null;
    var it = self.selected.iterator(.{});
    // 第一项按显示顺序取（列表里最上面那个），和用户看到的一致
    for (self.list.order.items) |i| if (i < self.selected.bit_length and self.selected.isSet(i)) {
        first = i;
        break;
    };
    if (first == null) first = if (it.next()) |i| @intCast(i) else null;
    const in_bin = binview.active(self);
    var tb: [32]u16 = undefined;
    var qb: [80]u16 = undefined;
    if (count == 1) {
        const dir = if (first) |i| self.list.items.items(.attrs)[i].DIRECTORY else false;
        const what: []const u8 = if (dir) i18n.pick("文件夹", "folder") else i18n.pick("文件", "file");
        return ask(self, .{
            .title = fmt(&tb, "删除{s}", .{what}),
            .question = if (permanent) fmt(&qb, "确实要永久删除此{s}吗？", .{what}) else fmt(&qb, "确实要把此{s}放入回收站吗？", .{what}),
            .note = if (permanent) i18n.T("此操作无法撤销。") else &.{},
            .idx = first,
            .default_yes = !permanent,
            .date_label = if (in_bin) i18n.T("删除日期：") else i18n.T("修改日期："),
        });
    }
    return ask(self, .{
        .title = i18n.T("删除多个项目"),
        .question = if (permanent) fmt(&qb, "确实要永久删除这 {d} 项吗？", .{count}) else fmt(&qb, "确实要把这 {d} 项放入回收站吗？", .{count}),
        .note = if (permanent) i18n.T("此操作无法撤销。") else &.{},
        .count = count,
        .first = first,
        .default_yes = !permanent,
    });
}
