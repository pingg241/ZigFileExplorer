//! 搜索框下面的下拉列表：最近搜过的（zfe 自己的 + 资源管理器的）和筛选关键词补全（core/searchhist.zig）。
//!
//!   点进搜索框就列出来，边打字边筛；↑↓ 选，回车或点一下就用它搜；选中自己的历史按 Delete 删掉这一条。
//!   命令面板“清除搜索历史”清掉 zfe 的历史，也清掉资源管理器的（和资源管理器“搜索选项 → 清除搜索历史”一样）。

const std = @import("std");
const core = @import("core");
const i18n = core.i18n;
const win32 = @import("../platform/win/win32.zig");
const d2d = @import("../platform/win/d2d.zig");
const App = @import("App.zig");

const hist = core.searchhist;
const L = std.unicode.utf8ToUtf16LeStringLiteral;

const zfe_key = L("Software\\zfe");
const zfe_value = L("SearchHistory");
const explorer_key = L("Software\\Microsoft\\Windows\\CurrentVersion\\Explorer\\WordWheelQuery");
const REG_MULTI_SZ = 7; // winnt.h
const RRF_RT_REG_MULTI_SZ = 0x00000020; // winreg.h

extern "advapi32" fn RegDeleteTreeW(win32.HKEY, ?[*:0]const u16) callconv(.winapi) i32;

const max_rows = 8;
const row_h: f32 = 30;
const min_w: f32 = 320;

pub const State = struct {
    loaded: bool = false,
    own: hist.History = .{},
    /// 资源管理器的历史（只读），在 explorer_arena 里
    explorer: std.ArrayList([]const u16) = .empty,
    explorer_arena: ?std.heap.ArenaAllocator = null,
    /// 当前列出来的建议（文字在 shown_arena 里）
    shown: std.ArrayList(hist.Suggestion) = .empty,
    shown_arena: ?std.heap.ArenaAllocator = null,
    open: bool = false,
    sel: ?usize = null,

    pub fn deinit(s: *State, gpa: std.mem.Allocator) void {
        s.own.deinit(gpa);
        if (s.explorer_arena) |*a| a.deinit();
        if (s.shown_arena) |*a| a.deinit();
    }
};

// ---------------------------------------------------------------- 读写注册表

fn load(self: *App) void {
    const st = &self.suggest;
    if (st.loaded) return;
    st.loaded = true;
    // 自己的：REG_MULTI_SZ
    var cb: u32 = 0;
    if (win32.RegGetValueW(win32.HKEY_CURRENT_USER, zfe_key, zfe_value, RRF_RT_REG_MULTI_SZ, null, null, &cb) == 0 and cb > 0 and cb < 1 << 20) {
        if (self.gpa.alloc(u16, cb / 2 + 1)) |buf| {
            defer self.gpa.free(buf);
            var got: u32 = cb;
            if (win32.RegGetValueW(win32.HKEY_CURRENT_USER, zfe_key, zfe_value, RRF_RT_REG_MULTI_SZ, null, buf.ptr, &got) == 0)
                st.own.load(self.gpa, buf[0 .. got / 2]) catch {};
        } else |_| {}
    }
    loadExplorer(self);
}

/// 资源管理器的 WordWheelQuery：按 MRUListEx 的顺序取；没有 MRUListEx 就按 0、1、2…… 取到第一个没有的为止。
fn loadExplorer(self: *App) void {
    const st = &self.suggest;
    if (st.explorer_arena) |*a| a.deinit();
    st.explorer = .empty;
    st.explorer_arena = .init(self.gpa);
    const a = st.explorer_arena.?.allocator();
    var mru_raw: [4 * 64]u8 = undefined;
    var cb: u32 = mru_raw.len;
    var idx_buf: [64]u32 = undefined;
    var order: []const u32 = undefined;
    var have_mru = false;
    if (win32.RegGetValueW(win32.HKEY_CURRENT_USER, explorer_key, L("MRUListEx"), win32.RRF_RT_REG_BINARY, null, &mru_raw, &cb) == 0) {
        order = hist.mruIndices(mru_raw[0..cb], &idx_buf);
        have_mru = true;
    } else {
        for (idx_buf[0..hist.max_history], 0..) |*v, i| v.* = @intCast(i);
        order = idx_buf[0..hist.max_history];
    }
    for (order) |i| {
        if (st.explorer.items.len >= hist.max_history) break;
        var name8: [12]u8 = undefined;
        const n8 = std.fmt.bufPrint(&name8, "{d}", .{i}) catch continue;
        var name: [12:0]u16 = @splat(0);
        for (n8, 0..) |c, k| name[k] = c;
        var data: [2048]u8 = undefined;
        var dcb: u32 = data.len;
        if (win32.RegGetValueW(win32.HKEY_CURRENT_USER, explorer_key, &name, win32.RRF_RT_ANY, null, &data, &dcb) != 0) {
            if (!have_mru) break;
            continue;
        }
        var wbuf: [1024]u16 = undefined;
        const text = hist.decodeEntry(data[0..dcb], &wbuf);
        if (text.len == 0) continue;
        var dup = false;
        for (st.explorer.items) |e| if (hist.eqlNoCase(e, text)) {
            dup = true;
            break;
        };
        if (dup) continue;
        const d = a.dupe(u16, text) catch break;
        st.explorer.append(a, d) catch break;
    }
}

fn save(self: *App) void {
    const data = self.suggest.own.serialize(self.gpa) catch return;
    defer self.gpa.free(data);
    // RegSetKeyValueW：子键不存在时会创建
    _ = win32.RegSetKeyValueW(win32.HKEY_CURRENT_USER, zfe_key, zfe_value, REG_MULTI_SZ, data.ptr, @intCast(data.len * 2));
}

/// 搜过 `q`（回车或离开搜索框时）：记进自己的历史。
pub fn record(self: *App, q: []const u16) void {
    load(self);
    self.suggest.own.add(self.gpa, q) catch return;
    save(self);
}

/// 命令面板“清除搜索历史”。
pub fn clearAll(self: *App) void {
    load(self);
    const st = &self.suggest;
    for (st.own.items.items) |s| self.gpa.free(s);
    st.own.items.clearRetainingCapacity();
    save(self);
    const rc = RegDeleteTreeW(win32.HKEY_CURRENT_USER, explorer_key);
    loadExplorer(self);
    close(self);
    // ERROR_FILE_NOT_FOUND（2）：资源管理器本来就没有历史
    if (rc == 0 or rc == 2) self.setNotice("已清除搜索历史", .{}, false) else self.setNotice("已清除 zfe 的搜索历史；资源管理器的没能清除（错误 {d}）", .{rc}, true);
}

// ---------------------------------------------------------------- 列表

/// 搜索框里的文字变了（或刚点进搜索框）：重新算建议。
pub fn refresh(self: *App, typed: []const u16) void {
    load(self);
    const st = &self.suggest;
    if (st.shown_arena) |*a| a.deinit();
    st.shown_arena = .init(self.gpa);
    st.shown = .empty;
    st.sel = null;
    hist.suggest(st.shown_arena.?.allocator(), typed, st.own.items.items, st.explorer.items, &st.shown, max_rows) catch {};
    st.open = st.shown.items.len > 0;
    self.invalidate();
}

pub fn close(self: *App) void {
    const st = &self.suggest;
    if (!st.open) return;
    st.open = false;
    st.sel = null;
    self.invalidate();
}

/// ↑↓：返回 true 表示下拉列表开着、处理了。
pub fn move(self: *App, delta: i32) bool {
    const st = &self.suggest;
    if (!st.open or st.shown.items.len == 0) return false;
    const n: i32 = @intCast(st.shown.items.len);
    const cur: i32 = if (st.sel) |s| @intCast(s) else if (delta > 0) -1 else n;
    const next = cur + delta;
    st.sel = if (next < 0 or next >= n) null else @intCast(next);
    self.invalidate();
    return true;
}

/// 回车时：选中了一条就把它填进搜索框（之后照常按回车搜索）。
pub fn pickSelected(self: *App) void {
    const st = &self.suggest;
    const i = st.sel orelse return;
    if (!st.open or i >= st.shown.items.len) return;
    setEditText(self, st.shown.items[i].text);
}

/// Delete：选中的是自己的历史就删掉它。返回 true 表示处理了（不再删编辑框里的字）。
pub fn deleteSelected(self: *App) bool {
    const st = &self.suggest;
    const i = st.sel orelse return false;
    if (!st.open or i >= st.shown.items.len) return false;
    const s = st.shown.items[i];
    switch (s.source) {
        .history => {
            _ = st.own.remove(self.gpa, s.text);
            save(self);
        },
        .explorer => self.setNotice("这一条是资源管理器的搜索历史，用命令面板“清除搜索历史”可以全部清掉", .{}, false),
        .filter => return false,
    }
    var buf: [1025]u16 = undefined;
    const n: usize = if (self.edit) |e| @intCast(@max(0, win32.GetWindowTextW(e, &buf, buf.len))) else 0;
    refresh(self, buf[0..n]);
    return true;
}

fn setEditText(self: *App, text: []const u16) void {
    const e = self.edit orelse return;
    var z: [1025]u16 = undefined;
    const n = @min(text.len, z.len - 1);
    @memcpy(z[0..n], text[0..n]);
    z[n] = 0;
    _ = win32.SetWindowTextW(e, z[0..n :0]);
    _ = win32.SendMessageW(e, win32.EM_SETSEL, n, @intCast(n));
}

// ---------------------------------------------------------------- 几何、鼠标、绘制

fn panel(self: *const App) d2d.RectF {
    const sr = self.searchRect();
    const w = @max(sr.right - sr.left, @min(min_w, self.width - 16));
    const rows: f32 = @floatFromInt(self.suggest.shown.items.len);
    return .{ .left = sr.right - w, .top = sr.bottom + 4, .right = sr.right, .bottom = sr.bottom + 4 + 6 + rows * row_h + 6 };
}

fn rowAt(self: *const App, x: f32, y: f32) ?usize {
    const r = panel(self);
    if (x < r.left or x >= r.right or y < r.top + 6) return null;
    const i: usize = @intFromFloat((y - r.top - 6) / row_h);
    return if (i < self.suggest.shown.items.len) i else null;
}

/// 鼠标按下（在 App 结束编辑之前调）：点在某一条上就用它搜。返回 true 表示处理了。
pub fn onMouseDown(self: *App, x: f32, y: f32) bool {
    const st = &self.suggest;
    if (!st.open or self.edit == null or self.edit_kind != .search) return false;
    const r = panel(self);
    if (x < r.left or x >= r.right or y < r.top or y >= r.bottom) return false;
    const i = rowAt(self, x, y) orelse return true;
    setEditText(self, st.shown.items[i].text);
    close(self);
    self.endRename(true); // 离开搜索框 = 用框里的文字搜
    return true;
}

/// 鼠标移动：悬停的那一条高亮（和键盘选中是同一个）。
pub fn onMouseMove(self: *App, x: f32, y: f32) void {
    const st = &self.suggest;
    if (!st.open) return;
    const i = rowAt(self, x, y) orelse return;
    if (st.sel != i) {
        st.sel = i;
        self.invalidate();
    }
}

pub fn paint(self: *App, p: App.Painter) void {
    const st = &self.suggest;
    if (!st.open or self.edit == null or self.edit_kind != .search) return;
    const pal = self.pal;
    const r = panel(self);
    var k: f32 = 1;
    while (k <= 5) : (k += 1) {
        const a: f32 = if (pal.dark) 0.10 else 0.035;
        p.fillRound(.{ .left = r.left - k, .top = r.top - k + 2, .right = r.right + k, .bottom = r.bottom + k + 2 }, 6 + k, .{ .r = 0, .g = 0, .b = 0, .a = a });
    }
    p.fillRound(r, 6, pal.toolbar);
    p.strokeRound(App.insetRect(r, 0.5), 6, pal.line, 1);
    for (st.shown.items, 0..) |s, i| {
        const y = r.top + 6 + @as(f32, @floatFromInt(i)) * row_h;
        const row: d2d.RectF = .{ .left = r.left + 4, .top = y, .right = r.right - 4, .bottom = y + row_h };
        if (st.sel == i) p.fillRound(row, 4, pal.sel);
        const g: d2d.RectF = .{ .left = row.left + 4, .top = y, .right = row.left + 28, .bottom = y + row_h };
        if (self.gfx.chevron) |f| {
            // Segoe Fluent Icons：History E81C，Filter E71C
            p.text(&[1]u16{if (s.source == .filter) 0xE71C else 0xE81C}, f, g, pal.text3);
        }
        const tag: []const u16 = switch (s.source) {
            .explorer => i18n.T("资源管理器"),
            .filter => i18n.T("筛选"),
            .history => &.{},
        };
        const tag_w: f32 = if (tag.len > 0) 76 else 0;
        p.text(s.text, self.gfx.text, .{ .left = row.left + 32, .top = y, .right = row.right - 8 - tag_w, .bottom = y + row_h }, pal.text);
        if (tag.len > 0) p.text(tag, self.gfx.text_right, .{ .left = row.right - 8 - tag_w, .top = y, .right = row.right - 8, .bottom = y + row_h }, pal.text3);
    }
}
