//! 云盘文件夹（OneDrive 等）：进到云盘里时自动加上“状态”列（资源管理器在 OneDrive 里也是这样），
//! 离开时去掉；状态图标和资源管理器一样：云 = 仅联机可用，空心绿勾 = 在此设备上可用，
//! 实心绿勾 = 始终保留在此设备上。哪些文件夹是云盘见 platform/win/cloudroots.zig。
//! “释放空间”“始终保留在此设备上”这些命令在系统右键菜单里（同步客户端自己加的）。

const std = @import("std");
const core = @import("core");
const d2d = @import("../platform/win/d2d.zig");
const cloudroots = @import("../platform/win/cloudroots.zig");
const App = @import("App.zig");

pub fn active(self: *const App) bool {
    return self.cloud.rootOf(self.path.items) != null;
}

/// 换了文件夹之后调：进云盘时没有“状态”列就自动加上，离开时把自动加的去掉。
pub fn syncColumns(self: *App) void {
    const in_cloud = active(self);
    if (in_cloud and !self.columns.has(.status)) {
        self.columns.toggle(.status);
        self.auto_status = true;
    } else if (!in_cloud and self.auto_status) {
        if (self.columns.has(.status)) self.columns.toggle(.status);
        self.auto_status = false;
        if (self.sort_key == .status) {
            self.sort_key = .name;
            self.sort_dir = .asc;
        }
    }
}

/// 画状态图标（中心 cx, cy）。不在云盘里的不画。
pub fn paintStatus(self: *const App, p: App.Painter, cx: f32, cy: f32, a: core.entries.Attributes) void {
    if (!active(self)) return;
    const pal = self.pal;
    switch (cloudroots.stateOf(a)) {
        .online => {
            if (self.gfx.icon) |f| {
                const g = [1]u16{0xE753}; // Cloud（Segoe Fluent Icons）
                p.text(&g, f, .{ .left = cx - 10, .top = cy - 10, .right = cx + 10, .bottom = cy + 10 }, pal.accent);
            } else {
                p.strokeRound(.{ .left = cx - 7, .top = cy - 4, .right = cx + 7, .bottom = cy + 4 }, 4, pal.accent, 1.2);
            }
        },
        .local, .pinned => |s| {
            const r: d2d.RectF = .{ .left = cx - 6.5, .top = cy - 6.5, .right = cx + 6.5, .bottom = cy + 6.5 };
            const check_color = if (s == .pinned) pal.content else pal.ok;
            if (s == .pinned) p.fillRound(r, 6.5, pal.ok) else p.strokeRound(r, 6.5, pal.ok, 1.2);
            p.brush.setColor(check_color);
            p.rt.drawLine(.{ .x = cx - 3, .y = cy + 0.2 }, .{ .x = cx - 0.8, .y = cy + 2.5 }, p.b(), 1.4);
            p.rt.drawLine(.{ .x = cx - 0.8, .y = cy + 2.5 }, .{ .x = cx + 3.3, .y = cy - 2.3 }, p.b(), 1.4);
        },
    }
}
