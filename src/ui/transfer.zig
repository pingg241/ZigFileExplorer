//! 复制 / 移动的两块界面（都是自己画的，跟着深色 / 浅色主题）：
//!
//! * 同名冲突对话框：目标里已经有同名项目时，开始之前问一次，和资源管理器的三个选项一样——
//!   替换目标中的文件 / 跳过这些文件 / 保留两者（新的改名为“名字 (2).扩展名”），
//!   同名的都是文件时还有“让我决定每个文件”（逐个比日期和大小，见 conflicteach.zig）。
//!   同名文件夹总是合并（资源管理器也是），选的处理方式作用于里面的同名文件。
//!   对话框开着时窗口的其余部分不接受输入。
//! * 进度面板：文件区右下角，每个进行中的任务一张卡片：进度条、已复制 / 总量、速度、剩余时间，
//!   暂停 / 继续、取消。开始后 400 ms 还没做完才出现（很快就做完的不闪一下）。
//!   总量由另一个线程统计（统计完之前进度条是“正在计算”），字节数来自 CopyFile2 的进度回调。

const std = @import("std");
const core = @import("core");
const i18n = core.i18n;
const win32 = @import("../platform/win/win32.zig");
const d2d = @import("../platform/win/d2d.zig");
const App = @import("App.zig");
const history = @import("history.zig");
const each_mod = @import("conflicteach.zig");

const L = std.unicode.utf8ToUtf16LeStringLiteral;

pub const Choice = enum { replace, skip, keep_both, decide };
pub const Row = each_mod.Row;

pub const State = struct {
    /// 等用户回答的任务（对话框开着）
    job: ?*App.CopyJob = null,
    /// 0..n_opts-1 = 选项，n_opts = 取消
    focus: u8 = 0,
    /// 第二页“让我决定每个文件”
    each: ?*each_mod.Each = null,
};

/// 选项有几个：同名的都是文件时多一个“让我决定每个文件”。
fn nOpts(job: *const App.CopyJob) u8 {
    return if (job.conflict_dirs == 0) 4 else 3;
}
const dlg_w: f32 = 460;
const opt_h: f32 = 58;
const card_w: f32 = 360;
const card_h: f32 = 92;
/// 展开后多出来的曲线区域
const graph_h: f32 = 76;

fn cardHeight(job: *const App.CopyJob) f32 {
    return if (job.expanded) card_h + graph_h else card_h;
}
const show_after_ms = 400;

pub fn modal(self: *const App) bool {
    return self.xfer.job != null;
}

/// 打开冲突对话框。
pub fn ask(self: *App, job: *App.CopyJob) void {
    if (self.xfer.job) |old| self.onConflictChoice(old, null);
    self.xfer = .{ .job = job };
    self.invalidate();
}

fn answer(self: *App, c: ?Choice) void {
    const job = self.xfer.job orelse return;
    if (c == .decide) {
        self.xfer.each = each_mod.create(self.gpa, job);
        self.invalidate();
        if (self.xfer.each != null) return;
        return answer(self, null); // 内存不足
    }
    self.xfer.job = null;
    self.invalidate();
    self.onConflictChoice(job, c);
}

/// 第二页“返回” / “继续”。
fn answerEach(self: *App, o: each_mod.Outcome) void {
    const e = self.xfer.each orelse return;
    switch (o) {
        .none => {},
        .back => {
            self.xfer.each = null;
            e.destroy(self.gpa);
        },
        .cont => {
            const job = self.xfer.job.?;
            self.xfer.each = null;
            self.xfer.job = null;
            each_mod.finalize(e);
            self.onConflictEach(job, e.rows);
            e.destroy(self.gpa);
        },
    }
    self.invalidate();
}

/// 窗口销毁时：对话框还开着的任务由 App 释放，这里只释放第二页。
pub fn deinit(self: *App) void {
    if (self.xfer.each) |e| e.destroy(self.gpa);
    self.xfer.each = null;
}

// ---------------------------------------------------------------- 对话框几何

fn dialogRect(self: *const App) d2d.RectF {
    const n: f32 = @floatFromInt(nOpts(self.xfer.job.?));
    const h: f32 = 96 + n * (opt_h + 6) + 56;
    const cx = self.width / 2;
    const cy = self.height / 2;
    return .{ .left = cx - dlg_w / 2, .top = cy - h / 2, .right = cx + dlg_w / 2, .bottom = cy + h / 2 };
}

fn buttonRect(self: *const App, i: u8) d2d.RectF {
    const r = dialogRect(self);
    if (i < nOpts(self.xfer.job.?)) {
        const top = r.top + 96 + @as(f32, @floatFromInt(i)) * (opt_h + 6);
        return .{ .left = r.left + 20, .top = top, .right = r.right - 20, .bottom = top + opt_h };
    }
    return .{ .left = r.right - 20 - 96, .top = r.bottom - 48, .right = r.right - 20, .bottom = r.bottom - 16 };
}

fn buttonAt(self: *const App, x: f32, y: f32) ?u8 {
    var i: u8 = 0;
    while (i <= nOpts(self.xfer.job.?)) : (i += 1) {
        const b = buttonRect(self, i);
        if (x >= b.left and x < b.right and y >= b.top and y < b.bottom) return i;
    }
    return null;
}

fn choiceOf(self: *const App, i: u8) ?Choice {
    if (i >= nOpts(self.xfer.job.?)) return null;
    return switch (i) {
        0 => .replace,
        1 => .skip,
        2 => .keep_both,
        else => .decide,
    };
}

// ---------------------------------------------------------------- 输入

/// 对话框开着时，窗口的输入消息都先到这里；返回 true 表示吃掉了。
pub fn onMessage(self: *App, msg: u32, wp: win32.WPARAM, lp: win32.LPARAM) bool {
    if (self.xfer.job == null) return false;
    if (self.xfer.each) |e| switch (msg) {
        win32.WM_MOUSEMOVE => {
            self.mouse_x = self.toDip(win32.xParam(lp));
            self.mouse_y = self.toDip(win32.yParam(lp));
            self.invalidate();
            return true;
        },
        win32.WM_LBUTTONDOWN => {
            answerEach(self, each_mod.onMouseDown(self, e, self.toDip(win32.xParam(lp)), self.toDip(win32.yParam(lp))));
            self.invalidate();
            return true;
        },
        win32.WM_MOUSEWHEEL => {
            const delta: i16 = @bitCast(win32.hiword(@as(isize, @bitCast(wp))));
            each_mod.onWheel(self, e, @as(f32, @floatFromInt(delta)) / win32.WHEEL_DELTA);
            self.invalidate();
            return true;
        },
        win32.WM_KEYDOWN => {
            answerEach(self, each_mod.onKey(self, e, wp));
            self.invalidate();
            return true;
        },
        else => {},
    };
    switch (msg) {
        win32.WM_MOUSEMOVE => {
            self.mouse_x = self.toDip(win32.xParam(lp));
            self.mouse_y = self.toDip(win32.yParam(lp));
            self.invalidate();
        },
        win32.WM_LBUTTONDOWN => {
            const x = self.toDip(win32.xParam(lp));
            const y = self.toDip(win32.yParam(lp));
            if (buttonAt(self, x, y)) |i| answer(self, choiceOf(self, i));
        },
        win32.WM_KEYDOWN => switch (wp) {
            win32.VK_ESCAPE => answer(self, null),
            win32.VK_RETURN, win32.VK_SPACE => answer(self, choiceOf(self, self.xfer.focus)),
            win32.VK_DOWN => move(self, 1),
            win32.VK_UP => move(self, nOpts(self.xfer.job.?)),
            win32.VK_TAB => move(self, if (App.keyDown(win32.VK_SHIFT)) nOpts(self.xfer.job.?) else 1),
            else => {},
        },
        win32.WM_LBUTTONUP, win32.WM_LBUTTONDBLCLK, win32.WM_RBUTTONDOWN, win32.WM_RBUTTONUP, win32.WM_CONTEXTMENU, win32.WM_MOUSEWHEEL, win32.WM_CHAR, win32.WM_SYSKEYDOWN, win32.WM_MBUTTONDOWN => {},
        else => return false,
    }
    return true;
}

fn move(self: *App, step: u8) void {
    self.xfer.focus = (self.xfer.focus + step) % (nOpts(self.xfer.job.?) + 1);
    self.invalidate();
}

// ---------------------------------------------------------------- 绘制

pub fn paint(self: *App, p: App.Painter) void {
    paintProgress(self, p);
    if (self.xfer.job) |job| paintDialog(self, p, job);
}

fn shadow(p: App.Painter, dark: bool, r: d2d.RectF, radius: f32) void {
    var k: f32 = 1;
    while (k <= 6) : (k += 1) {
        const a: f32 = if (dark) 0.10 else 0.035;
        p.fillRound(.{ .left = r.left - k, .top = r.top - k + 2, .right = r.right + k, .bottom = r.bottom + k + 2 }, radius + k, .{ .r = 0, .g = 0, .b = 0, .a = a });
    }
}

fn paintDialog(self: *App, p: App.Painter, job: *App.CopyJob) void {
    const pal = self.pal;
    // 整个窗口压暗：告诉用户现在只能回答这个问题
    p.fill(.{ .left = 0, .top = 0, .right = self.width, .bottom = self.height }, .{ .r = 0, .g = 0, .b = 0, .a = if (pal.dark) 0.45 else 0.25 });
    if (self.xfer.each) |e| return each_mod.paint(self, p, job, e);
    const r = dialogRect(self);
    shadow(p, pal.dark, r, 8);
    p.fillRound(r, 8, pal.toolbar);
    p.strokeRound(App.insetRect(r, 0.5), 8, pal.line, 1);

    var tb: [320]u16 = undefined;
    const verb: []const u8 = if (job.move) i18n.t("移动") else i18n.t("复制");
    const title = blk: {
        if (job.n_conflicts == 1) {
            const name = job.names[job.first_conflict];
            const kind: []const u8 = if (job.flags[job.first_conflict].dir) i18n.pick("文件夹", "folder") else i18n.pick("文件", "file");
            break :blk fmt(&tb, "目标已包含名为“{f}”的{s}", .{ W(name), kind });
        }
        break :blk fmt(&tb, "目标已包含 {d} 个同名项目", .{job.n_conflicts});
    };
    p.text(title, self.gfx.address, .{ .left = r.left + 20, .top = r.top + 18, .right = r.right - 20, .bottom = r.top + 44 }, pal.text);
    var sb: [320]u16 = undefined;
    const sub = fmt(&sb, "正在把 {d} 个项目从“{f}”{s}到“{f}”", .{ job.names.len, W(history.label(job.src_dir)), verb, W(history.label(job.dst_dir)) });
    p.text(sub, self.gfx.text, .{ .left = r.left + 20, .top = r.top + 48, .right = r.right - 20, .bottom = r.top + 70 }, pal.text2);

    const hover = buttonAt(self, self.mouse_x, self.mouse_y);
    var kb: [300]u16 = undefined;
    const keep_example: []const u16 = blk: {
        const i = job.first_conflict;
        var cand: [256]u16 = undefined;
        const c = core.copyname.candidate(&cand, job.names[i], job.flags[i].dir, .numbered, 2) orelse break :blk i18n.T("自动改名");
        break :blk fmt(&kb, "新的改名为“{f}”", .{W(c)});
    };
    const options = [4][2][]const u16{
        .{ i18n.T("替换目标中的文件"), if (job.conflict_dirs > 0) i18n.T("同名文件夹合并，里面的同名文件被替换") else i18n.T("用要放进去的文件替换已有的") },
        .{ i18n.T("跳过这些文件"), if (job.conflict_dirs > 0) i18n.T("同名文件夹合并，里面已有的同名文件不动") else i18n.T("同名的不动，只放其余的") },
        .{ i18n.T("保留两者"), keep_example },
        .{ i18n.T("让我决定每个文件"), i18n.T("逐个比较修改日期和大小，勾选要保留的") },
    };
    for (options[0..nOpts(job)], 0..) |o, k| {
        const i: u8 = @intCast(k);
        const b = buttonRect(self, i);
        const hot = hover == i;
        const focus = self.xfer.focus == i;
        p.fillRound(b, 6, if (hot) pal.sel_hover else if (focus) pal.sel else pal.field);
        p.strokeRound(App.insetRect(b, 0.5), 6, if (focus) pal.accent else pal.field_border, 1);
        // 左边一个强调色箭头（Win11 命令链接的样子）
        p.text(L("→"), self.gfx.address, .{ .left = b.left + 12, .top = b.top + 8, .right = b.left + 34, .bottom = b.top + 32 }, pal.accent);
        p.text(o[0], self.gfx.address, .{ .left = b.left + 38, .top = b.top + 8, .right = b.right - 12, .bottom = b.top + 32 }, pal.text);
        p.text(o[1], self.gfx.text, .{ .left = b.left + 38, .top = b.top + 30, .right = b.right - 12, .bottom = b.bottom - 6 }, pal.text2);
    }
    const ci = nOpts(job);
    const c = buttonRect(self, ci);
    const chot = hover == ci;
    p.fillRound(c, 4, if (chot) pal.hover else pal.field);
    p.strokeRound(App.insetRect(c, 0.5), 4, if (self.xfer.focus == ci) pal.accent else pal.field_border, 1);
    p.text(i18n.T("取消"), self.gfx.hint, c, pal.text);
}

// ---------------------------------------------------------------- 进度面板

fn visibleJob(self: *const App, job: *const App.CopyJob) bool {
    _ = self;
    return msSince(job.t0) >= show_after_ms;
}

/// 卡片从下往上叠；`below` 是这张下面那些卡片（含间距）一共多高。
fn cardRect(self: *const App, job: *const App.CopyJob, below: f32) d2d.RectF {
    const right = self.filesRight() - 16;
    const bottom = self.height - self.statusH() - 12 - below;
    return .{ .left = right - card_w, .top = bottom - cardHeight(job), .right = right, .bottom = bottom };
}

const CardButton = enum { more, pause, cancel };

fn cardButton(card: d2d.RectF, b: CardButton) d2d.RectF {
    const right = switch (b) {
        .cancel => card.right - 10,
        .pause => card.right - 10 - 56,
        .more => card.right - 10 - 56 - 56,
    };
    const w: f32 = if (b == .more) 28 else 52;
    return .{ .left = right - w, .top = card.top + 8, .right = right, .bottom = card.top + 32 };
}

/// 点在进度卡片上：暂停 / 继续 / 取消，或者只是点在卡片上（吃掉，不让下面的列表收到）。
pub fn onMouseDown(self: *App, x: f32, y: f32) bool {
    var below: f32 = 0;
    for (self.copy_jobs.items) |job| {
        if (!visibleJob(self, job)) continue;
        const card = cardRect(self, job, below);
        below += cardHeight(job) + 8;
        if (x < card.left or x >= card.right or y < card.top or y >= card.bottom) continue;
        inline for (.{ CardButton.more, CardButton.pause, CardButton.cancel }) |b| {
            const r = cardButton(card, b);
            if (x >= r.left and x < r.right and y >= r.top and y < r.bottom) {
                switch (b) {
                    .more => job.expanded = !job.expanded,
                    .pause => _ = job.pause.fetchXor(1, .monotonic),
                    .cancel => {
                        job.cancel.store(1, .monotonic);
                        job.pause.store(0, .monotonic);
                    },
                }
                self.invalidate();
            }
        }
        return true;
    }
    return false;
}

/// 每次进度定时器（100 ms）调用：按最近一段时间的增量算速度（指数平滑，不让数字乱跳）。
pub fn tick(self: *App) void {
    for (self.copy_jobs.items) |job| {
        const now = qpc();
        const bytes = job.stats.bytes.load(.monotonic);
        if (job.last_t != 0) {
            const dt = secondsBetween(job.last_t, now);
            if (dt > 0) {
                const inst = @as(f64, @floatFromInt(bytes -| job.last_bytes)) / dt;
                job.speed = if (job.speed == 0) inst else job.speed * 0.8 + inst * 0.2;
            }
        }
        if (job.pause.load(.monotonic) != 0) job.speed = 0;
        // 记进曲线：总量统计完了才知道百分比
        const total = job.total_bytes.load(.monotonic);
        if (job.counted.load(.acquire) and total > 0 and job.speed > 0) {
            const i: usize = @min(99, bytes * 100 / total);
            job.curve[i] = @floatCast(job.speed);
        }
        job.last_t = now;
        job.last_bytes = bytes;
    }
}

fn paintProgress(self: *App, p: App.Painter) void {
    const pal = self.pal;
    var below: f32 = 0;
    for (self.copy_jobs.items) |job| {
        if (!visibleJob(self, job)) continue;
        const card = cardRect(self, job, below);
        below += cardHeight(job) + 8;
        if (card.top < App.chrome_h) break;
        shadow(p, pal.dark, card, 8);
        p.fillRound(card, 8, pal.toolbar);
        p.strokeRound(App.insetRect(card, 0.5), 8, pal.line, 1);

        const paused = job.pause.load(.monotonic) != 0;
        const canceling = job.cancel.load(.monotonic) != 0;
        const verb: []const u8 = if (job.move) i18n.t("移动") else i18n.t("复制");
        var tb: [200]u16 = undefined;
        const title = if (canceling)
            fmt(&tb, "正在取消{s}…", .{verb})
        else
            fmt(&tb, "{s}{s} {d} 个项目到“{f}”", .{ if (paused) i18n.t("已暂停：") else i18n.t("正在"), verb, job.names.len, W(history.label(job.dst_dir)) });
        p.text(title, self.gfx.text, .{ .left = card.left + 14, .top = card.top + 10, .right = cardButton(card, .pause).left - 6, .bottom = card.top + 30 }, pal.text);

        const hx = self.mouse_x;
        const hy = self.mouse_y;
        inline for (.{ CardButton.more, CardButton.pause, CardButton.cancel }) |b| {
            const r = cardButton(card, b);
            const hot = hx >= r.left and hx < r.right and hy >= r.top and hy < r.bottom;
            if (hot) p.fillRound(r, 4, pal.hover);
            const label = switch (b) {
                .cancel => i18n.T("取消"),
                .pause => if (paused) i18n.T("继续") else i18n.T("暂停"),
                .more => if (job.expanded) L("▴") else L("▾"),
            };
            p.text(label, self.gfx.hint, r, if (canceling) pal.text3 else pal.accent);
        }

        // 进度条：总量统计完之前画一段来回走的“正在计算”
        const bar: d2d.RectF = .{ .left = card.left + 14, .top = card.top + 42, .right = card.right - 14, .bottom = card.top + 46 };
        p.fillRound(bar, 2, pal.track);
        const done = job.stats.bytes.load(.monotonic);
        const counted = job.counted.load(.acquire);
        const total = job.total_bytes.load(.monotonic);
        const w = bar.right - bar.left;
        if (counted and total > 0) {
            const frac = std.math.clamp(@as(f32, @floatFromInt(done)) / @as(f32, @floatFromInt(total)), 0, 1);
            p.fillRound(.{ .left = bar.left, .top = bar.top, .right = bar.left + w * frac, .bottom = bar.bottom }, 2, if (paused) pal.text3 else pal.accent);
        } else if (!job.move) {
            const phase: f32 = @floatCast(@mod(msSince(job.t0) / 1500.0, 1.0));
            const seg = w * 0.25;
            const x0 = bar.left + (w + seg) * phase - seg;
            p.fillRound(.{ .left = @max(bar.left, x0), .top = bar.top, .right = @min(bar.right, x0 + seg), .bottom = bar.bottom }, 2, pal.accent);
        }

        // 第三行：已复制 / 总量 · 速度 · 剩余时间
        var lb: [200]u16 = undefined;
        var line: std.ArrayList(u16) = .initBuffer(&lb);
        var hb: [40]u16 = undefined;
        appendW(&line, core.format.sizeHuman(&hb, done));
        if (counted) {
            appendW(&line, L(" / "));
            appendW(&line, core.format.sizeHuman(&hb, total));
        } else if (!job.move) {
            appendW(&line, i18n.T(" · 正在计算总量"));
        }
        const files = job.stats.files.load(.monotonic) + job.stats.links.load(.monotonic);
        var nb: [64]u16 = undefined;
        if (counted) {
            appendW(&line, fmt(&nb, " · {d} / {d} 个文件", .{ files, job.total_files.load(.monotonic) }));
        } else {
            appendW(&line, fmt(&nb, " · {d} 个文件", .{files}));
        }
        p.text(line.items, self.gfx.text, .{ .left = card.left + 14, .top = card.top + 52, .right = card.right - 14, .bottom = card.top + 72 }, pal.text2);
        if (!paused and !canceling and job.speed > 1) {
            var sb2: [120]u16 = undefined;
            var s2: std.ArrayList(u16) = .initBuffer(&sb2);
            appendW(&s2, i18n.T("速度 "));
            appendW(&s2, core.format.sizeHuman(&hb, @intFromFloat(job.speed)));
            appendW(&s2, L("/s"));
            if (counted and total > done) {
                const secs = @as(f64, @floatFromInt(total - done)) / job.speed;
                var rb: [64]u16 = undefined;
                appendW(&s2, remaining(&rb, secs));
            }
            p.text(s2.items, self.gfx.text, .{ .left = card.left + 14, .top = card.top + 70, .right = card.right - 14, .bottom = card.top + 90 }, pal.text3);
        }
        if (job.expanded) paintCurve(self, p, job, .{ .left = card.left + 14, .top = card.top + card_h, .right = card.right - 14, .bottom = card.bottom - 12 }, counted and total > 0, done, total);
    }
    // 卡片在动（来回走的条、速度）：进度定时器每 100 ms 重画一次，不用这里再要求重画
}

/// 速度曲线：横轴是完成的百分比，每 1% 一根柱子，高度按到目前为止最快的那一格；
/// 当前速度画一条横线（和资源管理器“详细信息”里的图一样）。
fn paintCurve(self: *App, p: App.Painter, job: *const App.CopyJob, r: d2d.RectF, known: bool, done: u64, total: u64) void {
    const pal = self.pal;
    p.fillRound(r, 4, pal.content);
    if (!known) {
        p.text(i18n.T("统计完总量后显示速度曲线"), self.gfx.hint, r, pal.text3);
        return;
    }
    const upto: usize = @min(100, done * 100 / total + 1);
    const peak = peakOf(job.curve[0..upto]);
    if (peak <= 0) return;
    const w = (r.right - r.left) / 100;
    const h = r.bottom - r.top - 4;
    var fill = pal.accent;
    fill.a = 0.35;
    for (job.curve[0..upto], 0..) |v, i| {
        if (v <= 0) continue;
        const x = r.left + @as(f32, @floatFromInt(i)) * w;
        const top = r.bottom - h * (v / peak);
        p.fill(.{ .left = x, .top = top, .right = x + @max(1, w), .bottom = r.bottom }, fill);
    }
    if (job.speed > 0) {
        const y = r.bottom - h * @min(1, @as(f32, @floatCast(job.speed)) / peak);
        p.fill(.{ .left = r.left, .top = y - 0.5, .right = r.right, .bottom = y + 0.5 }, pal.accent);
    }
}

fn peakOf(v: []const f32) f32 {
    var m: f32 = 0;
    for (v) |x| m = @max(m, x);
    return m;
}

/// “ · 剩余约 3 分钟”。
pub fn remaining(buf: []u16, secs: f64) []const u16 {
    if (secs < 1) return fmt(buf, " · 马上就好", .{});
    if (secs < 60) return fmt(buf, " · 剩余约 {d} 秒", .{@as(u64, @intFromFloat(@ceil(secs)))});
    if (secs < 3600) return fmt(buf, " · 剩余约 {d} 分钟", .{@as(u64, @intFromFloat(@ceil(secs / 60)))});
    const h: u64 = @intFromFloat(secs / 3600);
    const m: u64 = @intFromFloat(@mod(secs, 3600) / 60);
    return fmt(buf, " · 剩余约 {d} 小时 {d} 分钟", .{ h, m });
}

// ---------------------------------------------------------------- 小工具

/// 在格式串里用 {f} 插 UTF-16 文本。
const W16 = struct {
    s: []const u16,
    pub fn format(self: W16, w: *std.Io.Writer) std.Io.Writer.Error!void {
        var it = std.unicode.Utf16LeIterator.init(self.s);
        while (it.nextCodepoint() catch return) |cp| {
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
    var tmp: [1024]u8 = undefined;
    const s = i18n.bufPrint(&tmp, f, args) catch tmp[0..0];
    const n = std.unicode.utf8ToUtf16Le(buf, s) catch 0;
    return buf[0..n];
}

fn appendW(list: *std.ArrayList(u16), s: []const u16) void {
    const n = @min(s.len, list.capacity - list.items.len);
    list.appendSliceAssumeCapacity(s[0..n]);
}

const qpc = App.qpc;

fn secondsBetween(a: i64, b: i64) f64 {
    var f: i64 = 1;
    _ = std.os.windows.ntdll.RtlQueryPerformanceFrequency(&f);
    return @as(f64, @floatFromInt(b - a)) / @as(f64, @floatFromInt(f));
}

fn msSince(t0: i64) f64 {
    return secondsBetween(t0, qpc()) * 1000;
}

test "剩余时间" {
    var b: [64]u16 = undefined;
    try std.testing.expectEqualSlices(u16, L(" · 剩余约 5 秒"), remaining(&b, 4.2));
    try std.testing.expectEqualSlices(u16, L(" · 剩余约 2 分钟"), remaining(&b, 61));
    try std.testing.expectEqualSlices(u16, L(" · 剩余约 1 小时 30 分钟"), remaining(&b, 5400));
}
