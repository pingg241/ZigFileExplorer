//! 屏幕阅读器（讲述人、NVDA、JAWS）用的 UI Automation 接口。
//!
//! 整个窗口是 Direct2D 自己画的，没有子控件，系统不知道里面有什么。这里按 UIA 的“片段”模型
//! （IRawElementProviderFragment）把界面描述出来：
//!
//!   窗口（片段根，属性由系统的 HWND 提供者补齐：标题、窗口类型）
//!   ├─ 后退 / 前进 / 向上 / 刷新（按钮：Invoke）
//!   ├─ 地址（编辑框：Value，SetValue 就是在地址栏输入路径回车）
//!   ├─ 导航窗格（树：TreeItem 按层级嵌套，Invoke 打开，ExpandCollapse 展开 / 收起）
//!   └─ 项目视图（列表：Selection；每一项 ListItem：SelectionItem、Invoke 打开、ScrollItem）
//!
//! 窗口收到 WM_GETOBJECT（lParam = UiaRootObjectId）时用 UiaReturnRawElementProvider 交出片段根。
//! 每个元素是一个小 COM 对象（引用计数，带着几张接口表），只记“是哪一个”（按钮几号 / 第几行 + 条目下标 /
//! 导航节点下标）和当时的“代号”：列表或导航树变了（换目录、排序、刷新、展开）代号就变，旧元素再被问到时
//! 返回 UIA_E_ELEMENTNOTAVAILABLE，屏幕阅读器会重新取。窗口销毁后所有元素都失效。
//!
//! 焦点：键盘焦点在文件列表的焦点行上；焦点行或列表变了，画完这一帧后发 AutomationFocusChanged
//! （只在有 UIA 客户端在听时）。重命名、地址栏输入用的是真的 Edit 子窗口，系统自己会描述它。
//!
//! 线程：ProviderOptions_UseComThreading，主线程是 STA，UIA 的调用都回到主线程上（ProviderOptions 文档）。
//! Invoke 要立即返回（IInvokeProvider::Invoke 文档），所以打开、导航都 PostMessage 给窗口再做。
//!
//! 常量、IID、接口方法顺序都对照 Zig 自带 mingw-w64 头文件 uiautomationcore.h / uiautomationcoreapi.h /
//! uiautomationclient.h（UIA_*Id 的数值）。uiautomationcore.dll 和 oleaut32.dll 用到时才加载。

const std = @import("std");
const i18n = @import("core").i18n;
const App = @import("App.zig");
const win32 = @import("../platform/win/win32.zig");
const com = @import("../platform/win/com.zig");
const lazydll = @import("../platform/win/lazydll.zig");
const d2d = @import("../platform/win/d2d.zig");
const navpane = @import("navpane.zig");
const drivesview = @import("drivesview.zig");

const GUID = com.GUID;
const HRESULT = com.HRESULT;
const L = std.unicode.utf8ToUtf16LeStringLiteral;
const gpa = std.heap.smp_allocator;

fn guid(comptime s: []const u8) GUID {
    return GUID.parse("{" ++ s ++ "}");
}

const IID_IUnknown = guid("00000000-0000-0000-c000-000000000046");
const IID_Simple = guid("d6dd68d1-86fd-4332-8666-9abedea2d24c");
const IID_Fragment = guid("f7063da8-8359-439c-9297-bbc5299a7d87");
const IID_FragmentRoot = guid("620ce2a5-ab8f-40a9-86cb-de3c75599b58");
const IID_Invoke = guid("54fcb24b-e18e-47a2-b4d3-eccbe77599a2");
const IID_Selection = guid("fb8b03af-3bdf-48d4-bd36-1a65793be168");
const IID_SelectionItem = guid("2acad808-b2d4-452d-a407-91ff1ad167b2");
const IID_ScrollItem = guid("2360c714-4bf1-4b26-ba65-9b21316127eb");
const IID_Value = guid("c7935180-6fb3-4201-b174-7df73adbf64a");
const IID_ExpandCollapse = guid("d847d3a5-cab0-4a98-8c32-ecb45c59ad24");

const S_OK: HRESULT = 0;
const E_NOINTERFACE: HRESULT = @bitCast(@as(u32, 0x80004002));
const E_INVALIDARG: HRESULT = @bitCast(@as(u32, 0x80070057));
const E_OUTOFMEMORY: HRESULT = @bitCast(@as(u32, 0x8007000E));
const E_FAIL: HRESULT = @bitCast(@as(u32, 0x80004005));
const UIA_E_ELEMENTNOTENABLED: HRESULT = @bitCast(@as(u32, 0x80040200));
const UIA_E_ELEMENTNOTAVAILABLE: HRESULT = @bitCast(@as(u32, 0x80040201));
const UIA_E_INVALIDOPERATION: HRESULT = @bitCast(@as(u32, 0x80131509));

/// UiaRootObjectId（uiautomationcoreapi.h）
const root_object_id: isize = -25;
const ProviderOptions_ServerSideProvider = 0x2;
const ProviderOptions_UseComThreading = 0x20;
const UiaAppendRuntimeId = 3;

// 控件模式 / 属性 / 控件类型 / 事件的编号（uiautomationclient.h）
const Pattern = struct {
    const invoke = 10000;
    const selection = 10001;
    const value = 10002;
    const expand_collapse = 10005;
    const selection_item = 10010;
    const scroll_item = 10017;
};
const Prop = struct {
    const control_type = 30003;
    const name = 30005;
    const has_keyboard_focus = 30008;
    const is_keyboard_focusable = 30009;
    const is_enabled = 30010;
    const automation_id = 30011;
    const class_name = 30012;
    const item_type = 30021;
    const is_offscreen = 30022;
    const position_in_set = 30152;
    const size_of_set = 30153;
    const level = 30154;
};
const Ctl = struct {
    const button = 50000;
    const edit = 50004;
    const list_item = 50007;
    const list = 50008;
    const tree = 50023;
    const tree_item = 50024;
};
const Event = struct {
    const structure_changed = 20002;
    const focus_changed = 20005;
};
const StructureChangeType_ChildrenInvalidated = 2;
const ExpandCollapseState = struct {
    const collapsed = 0;
    const expanded = 1;
    const leaf = 3;
};

// NavigateDirection
const Nav = struct {
    const parent = 0;
    const next = 1;
    const prev = 2;
    const first = 3;
    const last = 4;
};

/// VARIANT（oaidl.h）：vt + 3 个保留字 + 16 字节联合体，x64 上 24 字节。
const VARIANT = extern struct {
    vt: u16 = 0,
    r: [3]u16 = .{ 0, 0, 0 },
    a: u64 = 0,
    b: u64 = 0,
};
const VT_I4 = 3;
const VT_BSTR = 8;
const VT_BOOL = 11;
const VT_UNKNOWN = 13;

/// struct UiaRect（uiautomationcore.h）：屏幕像素。
const UiaRect = extern struct { left: f64, top: f64, width: f64, height: f64 };

const SAFEARRAY = opaque {};
const BSTR = [*]u16;

// ---------------------------------------------------------------- 用到时才加载的函数

const P = struct {
    const ReturnRawElementProvider = lazydll.Proc("uiautomationcore.dll", "UiaReturnRawElementProvider", *const fn (win32.HWND, win32.WPARAM, win32.LPARAM, ?*anyopaque) callconv(.winapi) win32.LRESULT);
    const HostProviderFromHwnd = lazydll.Proc("uiautomationcore.dll", "UiaHostProviderFromHwnd", *const fn (win32.HWND, *?*anyopaque) callconv(.winapi) HRESULT);
    const RaiseAutomationEvent = lazydll.Proc("uiautomationcore.dll", "UiaRaiseAutomationEvent", *const fn (*anyopaque, i32) callconv(.winapi) HRESULT);
    const RaiseStructureChangedEvent = lazydll.Proc("uiautomationcore.dll", "UiaRaiseStructureChangedEvent", *const fn (*anyopaque, i32, ?[*]i32, i32) callconv(.winapi) HRESULT);
    const ClientsAreListening = lazydll.Proc("uiautomationcore.dll", "UiaClientsAreListening", *const fn () callconv(.winapi) i32);
    const DisconnectProvider = lazydll.Proc("uiautomationcore.dll", "UiaDisconnectProvider", *const fn (*anyopaque) callconv(.winapi) HRESULT);
    const SysAllocStringLen = lazydll.Proc("oleaut32.dll", "SysAllocStringLen", *const fn (?[*]const u16, u32) callconv(.winapi) ?BSTR);
    const SafeArrayCreateVector = lazydll.Proc("oleaut32.dll", "SafeArrayCreateVector", *const fn (u16, i32, u32) callconv(.winapi) ?*SAFEARRAY);
    const SafeArrayPutElement = lazydll.Proc("oleaut32.dll", "SafeArrayPutElement", *const fn (*SAFEARRAY, *const i32, *const anyopaque) callconv(.winapi) HRESULT);
    const SafeArrayDestroy = lazydll.Proc("oleaut32.dll", "SafeArrayDestroy", *const fn (*SAFEARRAY) callconv(.winapi) HRESULT);
};

fn bstr(s: []const u16) ?BSTR {
    const f = P.SysAllocStringLen.get() orelse return null;
    return f(s.ptr, @intCast(s.len));
}

fn listening() bool {
    const f = P.ClientsAreListening.get() orelse return false;
    return f() != 0;
}

// ---------------------------------------------------------------- 状态（一个进程一个窗口）

var app: ?*App = null;
var root: ?*Node = null;
/// 列表 / 导航树的代号和用来发现变化的指纹
var list_gen: u32 = 1;
var list_fp: u64 = 0;
var nav_gen: u32 = 1;
var nav_fp: u64 = 0;
/// 上一次报告给 UIA 的焦点（行、条目、代号）；null = 还没报告过 / 焦点不在列表里
var last_focus: ?[3]u32 = null;

/// 发给窗口的消息：wParam = Action，lParam 见各项。
pub const WM_UIA = win32.WM_APP + 40;
const Action = enum(usize) {
    /// lParam = 按钮编号
    button,
    /// lParam = 行（打开前核对代号，见 posted_gen）
    open_row,
    /// lParam = 导航节点下标
    open_nav,
    /// lParam = 堆上的 u16 字符串（Text），处理后释放
    address,
};
const Text = struct { s: []u16 };
var posted_gen: u32 = 0;

fn fingerprints(a: *App) void {
    // 列表：显示顺序（排序、筛选、增删都会变）、条目数、名字缓冲区、当前路径
    var h = std.hash.Wyhash.init(0);
    h.update(std.mem.sliceAsBytes(a.list.order.items));
    h.update(std.mem.asBytes(&a.list.items.len));
    h.update(std.mem.asBytes(&a.list.names.items.ptr));
    h.update(std.mem.sliceAsBytes(a.path.items));
    const lf = h.final();
    if (lf != list_fp) {
        list_fp = lf;
        list_gen +%= 1;
    }
    // 导航树：每个节点的路径缓冲区是单独分配的，展开 / 收起 / 重建都会让这串地址变
    var g = std.hash.Wyhash.init(1);
    for (a.nav.nodes.items) |n| {
        g.update(std.mem.asBytes(&n.path.ptr));
        g.update(std.mem.asBytes(&n.depth));
    }
    const nf = g.final();
    if (nf != nav_fp) {
        nav_fp = nf;
        nav_gen +%= 1;
    }
}

// ---------------------------------------------------------------- 元素

const Kind = enum(u8) { root, button, address, tree, nav, list, item };

const Iface = extern struct { vtbl: *const anyopaque };

const Node = struct {
    simple: Iface = .{ .vtbl = &Simple.vtbl },
    frag: Iface = .{ .vtbl = &Fragment.vtbl },
    froot: Iface = .{ .vtbl = &FragmentRoot.vtbl },
    invoke: Iface = .{ .vtbl = &Invoke.vtbl },
    selection: Iface = .{ .vtbl = &Selection.vtbl },
    sel_item: Iface = .{ .vtbl = &SelectionItem.vtbl },
    scroll_item: Iface = .{ .vtbl = &ScrollItem.vtbl },
    value: Iface = .{ .vtbl = &Value.vtbl },
    expand: Iface = .{ .vtbl = &ExpandCollapse.vtbl },
    refs: std.atomic.Value(u32) = .init(1),
    kind: Kind,
    /// 按钮编号 / 行 / 导航节点下标
    i: u32 = 0,
    /// 条目下标（列表项）
    idx: u32 = 0,
    gen: u32 = 0,

    fn new(kind: Kind, i: u32) ?*Node {
        const n = gpa.create(Node) catch return null;
        n.* = .{ .kind = kind, .i = i };
        switch (kind) {
            .item => {
                n.gen = list_gen;
                if (app) |a| if (i < a.list.order.items.len) {
                    n.idx = a.list.order.items[i];
                };
            },
            .nav => n.gen = nav_gen,
            else => {},
        }
        return n;
    }

    fn release(n: *Node) u32 {
        const left = n.refs.fetchSub(1, .acq_rel) - 1;
        if (left == 0) gpa.destroy(n);
        return left;
    }

    /// 元素还对得上界面就返回 App。
    fn live(n: *const Node) ?*App {
        const a = app orelse return null;
        switch (n.kind) {
            .item => {
                if (n.gen != list_gen) return null;
                const order = a.list.order.items;
                if (n.i >= order.len or order[n.i] != n.idx) return null;
            },
            .nav => {
                if (n.gen != nav_gen) return null;
                if (n.i >= a.nav.nodes.items.len) return null;
            },
            else => {},
        }
        return a;
    }

    fn query(n: *Node, riid: *const GUID, out: *?*anyopaque) HRESULT {
        const r: ?*Iface = if (eq(riid, &IID_IUnknown) or eq(riid, &IID_Simple))
            &n.simple
        else if (eq(riid, &IID_Fragment))
            &n.frag
        else if (eq(riid, &IID_FragmentRoot) and n.kind == .root)
            &n.froot
        else
            n.pattern(riid);
        out.* = r;
        if (r == null) return E_NOINTERFACE;
        _ = n.refs.fetchAdd(1, .monotonic);
        return S_OK;
    }

    fn pattern(n: *Node, riid: *const GUID) ?*Iface {
        const id: i32 = if (eq(riid, &IID_Invoke)) Pattern.invoke else if (eq(riid, &IID_Selection)) Pattern.selection else if (eq(riid, &IID_SelectionItem)) Pattern.selection_item else if (eq(riid, &IID_ScrollItem)) Pattern.scroll_item else if (eq(riid, &IID_Value)) Pattern.value else if (eq(riid, &IID_ExpandCollapse)) Pattern.expand_collapse else return null;
        return n.patternById(id);
    }

    fn patternById(n: *Node, id: i32) ?*Iface {
        return switch (n.kind) {
            .button => if (id == Pattern.invoke) &n.invoke else null,
            .address => if (id == Pattern.value) &n.value else null,
            .list => if (id == Pattern.selection) &n.selection else null,
            .item => switch (id) {
                Pattern.invoke => &n.invoke,
                Pattern.selection_item => &n.sel_item,
                Pattern.scroll_item => &n.scroll_item,
                else => null,
            },
            .nav => switch (id) {
                Pattern.invoke => &n.invoke,
                Pattern.scroll_item => &n.scroll_item,
                Pattern.expand_collapse => &n.expand,
                else => null,
            },
            else => null,
        };
    }
};

fn eq(a: *const GUID, b: *const GUID) bool {
    return std.meta.eql(a.*, b.*);
}

/// 新建一个元素，交出它的某个接口（引用归调用方）。
fn hand(kind: Kind, i: u32, comptime field: []const u8, out: *?*anyopaque) HRESULT {
    const n = Node.new(kind, i) orelse return E_OUTOFMEMORY;
    out.* = &@field(n, field);
    return S_OK;
}

fn handRoot(comptime field: []const u8, out: *?*anyopaque) HRESULT {
    const r = root orelse {
        out.* = null;
        return UIA_E_ELEMENTNOTAVAILABLE;
    };
    _ = r.refs.fetchAdd(1, .monotonic);
    out.* = &@field(r, field);
    return S_OK;
}

/// 每个接口的 IUnknown 三个方法：从接口指针找回所在的 Node。
fn Unknown(comptime field: []const u8) type {
    return struct {
        fn node(p: *Iface) *Node {
            return @alignCast(@fieldParentPtr(field, p));
        }
        fn qi(p: *Iface, riid: *const GUID, out: *?*anyopaque) callconv(.winapi) HRESULT {
            return node(p).query(riid, out);
        }
        fn addRef(p: *Iface) callconv(.winapi) u32 {
            return node(p).refs.fetchAdd(1, .monotonic) + 1;
        }
        fn release(p: *Iface) callconv(.winapi) u32 {
            return node(p).release();
        }
        const head = [3]*const anyopaque{ @ptrCast(&qi), @ptrCast(&addRef), @ptrCast(&release) };
    };
}

// ---------------------------------------------------------------- 顶层子元素的顺序

const top_kinds = [_]Kind{ .button, .button, .button, .button, .address, .tree, .list };
fn topPos(n: *const Node) usize {
    return switch (n.kind) {
        .button => n.i,
        .address => 4,
        .tree => 5,
        .list => 6,
        else => unreachable,
    };
}
fn topAt(pos: usize, out: *?*anyopaque) HRESULT {
    const k = top_kinds[pos];
    return hand(k, if (k == .button) @intCast(pos) else 0, "frag", out);
}

// ---------------------------------------------------------------- 导航树的层级

fn navNodes(a: *const App) []const navpane.Node {
    return a.nav.nodes.items;
}

fn navUsable(n: navpane.Node) bool {
    return n.kind != .separator;
}

fn navParent(a: *const App, i: usize) ?usize {
    const nodes = navNodes(a);
    const d = nodes[i].depth;
    var j = i;
    while (j > 0) {
        j -= 1;
        if (nodes[j].depth < d) return j;
    }
    return null;
}

fn navNext(a: *const App, i: usize) ?usize {
    const nodes = navNodes(a);
    const d = nodes[i].depth;
    var j = i + 1;
    while (j < nodes.len) : (j += 1) {
        if (nodes[j].depth < d) return null;
        if (nodes[j].depth == d and navUsable(nodes[j])) return j;
    }
    return null;
}

fn navPrev(a: *const App, i: usize) ?usize {
    const nodes = navNodes(a);
    const d = nodes[i].depth;
    var j = i;
    while (j > 0) {
        j -= 1;
        if (nodes[j].depth < d) return null;
        if (nodes[j].depth == d and navUsable(nodes[j])) return j;
    }
    return null;
}

/// 第一个 / 最后一个孩子；`parent` = null 是树的顶层。
fn navChild(a: *const App, parent: ?usize, last: bool) ?usize {
    const nodes = navNodes(a);
    const start = if (parent) |p| p + 1 else 0;
    const d: u8 = if (parent) |p| nodes[p].depth + 1 else 0;
    var found: ?usize = null;
    var j = start;
    while (j < nodes.len) : (j += 1) {
        if (nodes[j].depth < d) break;
        if (nodes[j].depth == d and navUsable(nodes[j])) {
            if (!last) return j;
            found = j;
        }
    }
    return found;
}

fn navPosInSet(a: *const App, i: usize) [2]i32 {
    const nodes = navNodes(a);
    const d = nodes[i].depth;
    const first = if (navParent(a, i)) |p| p + 1 else 0;
    var pos: i32 = 0;
    var size: i32 = 0;
    var j = first;
    while (j < nodes.len) : (j += 1) {
        if (nodes[j].depth < d) break;
        if (nodes[j].depth == d and navUsable(nodes[j])) {
            size += 1;
            if (j <= i) pos += 1;
        }
    }
    return .{ pos, size };
}

// ---------------------------------------------------------------- 几何

fn rectOf(a: *App, n: *const Node) ?d2d.RectF {
    return switch (n.kind) {
        .root => null,
        .button => App.Button.rect(@fromBackingInt(@intCast(n.i))),
        .address => a.addressRect(),
        .tree => .{ .left = 0, .top = navpane.top(), .right = a.nav.width, .bottom = navpane.bottom(a) },
        .nav => navpane.nodeRect(a, n.i),
        .list => .{ .left = a.listLeft(), .top = a.listTop(), .right = a.contentRight(), .bottom = a.listTop() + a.listHeight() },
        .item => a.rowRect(n.i),
    };
}

/// 能看见的部分（裁到所在区域里）；完全看不见返回 null。
fn visibleRect(a: *App, n: *const Node) ?d2d.RectF {
    var r = rectOf(a, n) orelse return null;
    const clip: d2d.RectF = switch (n.kind) {
        .nav => .{ .left = 0, .top = navpane.top(), .right = a.nav.width, .bottom = navpane.bottom(a) },
        .item => .{ .left = a.listLeft(), .top = a.listTop(), .right = a.contentRight(), .bottom = a.listTop() + a.listHeight() },
        else => return r,
    };
    r.left = @max(r.left, clip.left);
    r.top = @max(r.top, clip.top);
    r.right = @min(r.right, clip.right);
    r.bottom = @min(r.bottom, clip.bottom);
    if (r.right <= r.left or r.bottom <= r.top) return null;
    return r;
}

fn toScreen(a: *App, r: d2d.RectF) UiaRect {
    var o: win32.POINT = .{ .x = 0, .y = 0 };
    _ = win32.ClientToScreen(a.hwnd, &o);
    const s: f64 = a.dpi / 96.0;
    return .{
        .left = @as(f64, @floatFromInt(o.x)) + r.left * s,
        .top = @as(f64, @floatFromInt(o.y)) + r.top * s,
        .width = (r.right - r.left) * s,
        .height = (r.bottom - r.top) * s,
    };
}

// ---------------------------------------------------------------- IRawElementProviderSimple

const Simple = struct {
    const U = Unknown("simple");

    fn options(_: *Iface, out: *i32) callconv(.winapi) HRESULT {
        out.* = ProviderOptions_ServerSideProvider | ProviderOptions_UseComThreading;
        return S_OK;
    }

    fn getPattern(p: *Iface, id: i32, out: *?*anyopaque) callconv(.winapi) HRESULT {
        const n = U.node(p);
        out.* = null;
        if (n.live() == null) return UIA_E_ELEMENTNOTAVAILABLE;
        if (n.patternById(id)) |r| {
            _ = n.refs.fetchAdd(1, .monotonic);
            out.* = r;
        }
        return S_OK;
    }

    fn getProperty(p: *Iface, id: i32, out: *VARIANT) callconv(.winapi) HRESULT {
        const n = U.node(p);
        out.* = .{};
        const a = n.live() orelse return UIA_E_ELEMENTNOTAVAILABLE;
        property(a, n, id, out);
        return S_OK;
    }

    fn host(p: *Iface, out: *?*anyopaque) callconv(.winapi) HRESULT {
        const n = U.node(p);
        out.* = null;
        if (n.kind != .root) return S_OK;
        const a = app orelse return UIA_E_ELEMENTNOTAVAILABLE;
        const f = P.HostProviderFromHwnd.get() orelse return E_FAIL;
        return f(a.hwnd, out);
    }

    const vtbl = U.head ++ [_]*const anyopaque{ @ptrCast(&options), @ptrCast(&getPattern), @ptrCast(&getProperty), @ptrCast(&host) };
};

fn setI4(v: *VARIANT, x: i32) void {
    v.* = .{ .vt = VT_I4, .a = @as(u32, @bitCast(x)) };
}
fn setBool(v: *VARIANT, x: bool) void {
    // VARIANT_TRUE = -1（16 位）
    v.* = .{ .vt = VT_BOOL, .a = if (x) 0xFFFF else 0 };
}
fn setStr(v: *VARIANT, s: []const u16) void {
    const b = bstr(s) orelse return;
    v.* = .{ .vt = VT_BSTR, .a = @intFromPtr(b) };
}

fn listHasFocus(a: *const App) bool {
    return a.focused and a.edit == null;
}

fn property(a: *App, n: *const Node, id: i32, out: *VARIANT) void {
    // 子元素默认不算“可用”（没有 HWND 的元素系统不替我们答），客户端会拒绝对它 SetValue、Invoke
    if (id == Prop.is_enabled and n.kind != .root and n.kind != .button) return setBool(out, true);
    switch (n.kind) {
        // 窗口本身：标题、类型、位置都由系统的 HWND 提供者给
        .root => if (id == Prop.class_name) setStr(out, L("zfe")),
        .button => {
            const b: App.Button = @fromBackingInt(@intCast(n.i));
            switch (id) {
                Prop.control_type => setI4(out, Ctl.button),
                Prop.name => setStr(out, switch (b) {
                    .back => i18n.T("后退"),
                    .forward => i18n.T("前进"),
                    .up => i18n.T("向上一级"),
                    .refresh => i18n.T("刷新"),
                }),
                Prop.automation_id => setStr(out, switch (b) {
                    .back => L("Back"),
                    .forward => L("Forward"),
                    .up => L("Up"),
                    .refresh => L("Refresh"),
                }),
                Prop.is_enabled => setBool(out, a.buttonEnabled(b)),
                Prop.is_keyboard_focusable => setBool(out, false),
                else => {},
            }
        },
        .address => switch (id) {
            Prop.control_type => setI4(out, Ctl.edit),
            Prop.name => setStr(out, i18n.T("地址")),
            Prop.automation_id => setStr(out, L("Address")),
            Prop.is_keyboard_focusable => setBool(out, true),
            else => {},
        },
        .tree => switch (id) {
            Prop.control_type => setI4(out, Ctl.tree),
            Prop.name => setStr(out, i18n.T("导航窗格")),
            Prop.automation_id => setStr(out, L("NavigationPane")),
            else => {},
        },
        .list => switch (id) {
            Prop.control_type => setI4(out, Ctl.list),
            Prop.name => setStr(out, i18n.T("项目视图")),
            Prop.automation_id => setStr(out, L("ItemsView")),
            Prop.is_keyboard_focusable => setBool(out, true),
            Prop.has_keyboard_focus => setBool(out, listHasFocus(a) and a.focus == null),
            else => {},
        },
        .item => {
            const attrs = a.list.items.items(.attrs)[n.idx];
            switch (id) {
                Prop.control_type => setI4(out, Ctl.list_item),
                Prop.name => setStr(out, a.displayName(a.list.name(n.idx), attrs)),
                Prop.item_type => setStr(out, if (drivesview.active(a)) i18n.T("驱动器") else if (attrs.DIRECTORY) i18n.T("文件夹") else i18n.T("文件")),
                Prop.is_keyboard_focusable => setBool(out, true),
                Prop.has_keyboard_focus => setBool(out, listHasFocus(a) and a.focus == n.i),
                Prop.is_offscreen => setBool(out, visibleRect(a, n) == null),
                Prop.position_in_set => setI4(out, @intCast(n.i + 1)),
                Prop.size_of_set => setI4(out, @intCast(a.list.order.items.len)),
                else => {},
            }
        },
        .nav => {
            const node = navNodes(a)[n.i];
            switch (id) {
                Prop.control_type => setI4(out, Ctl.tree_item),
                Prop.name => setStr(out, @import("navpane.zig").displayLabel(node)),
                Prop.is_offscreen => setBool(out, visibleRect(a, n) == null),
                Prop.level => setI4(out, @as(i32, node.depth) + 1),
                Prop.position_in_set => setI4(out, navPosInSet(a, n.i)[0]),
                Prop.size_of_set => setI4(out, navPosInSet(a, n.i)[1]),
                else => {},
            }
        },
    }
}

// ---------------------------------------------------------------- IRawElementProviderFragment

const Fragment = struct {
    const U = Unknown("frag");

    fn navigate(p: *Iface, dir: i32, out: *?*anyopaque) callconv(.winapi) HRESULT {
        const n = U.node(p);
        out.* = null;
        const a = n.live() orelse return UIA_E_ELEMENTNOTAVAILABLE;
        switch (n.kind) {
            .root => switch (dir) {
                Nav.first => return topAt(0, out),
                Nav.last => return topAt(top_kinds.len - 1, out),
                else => {},
            },
            .button, .address, .tree, .list => {
                const pos = topPos(n);
                switch (dir) {
                    Nav.parent => return handRoot("frag", out),
                    Nav.next => if (pos + 1 < top_kinds.len) return topAt(pos + 1, out),
                    Nav.prev => if (pos > 0) return topAt(pos - 1, out),
                    Nav.first, Nav.last => {
                        const last = dir == Nav.last;
                        if (n.kind == .tree) {
                            if (navChild(a, null, last)) |c| return hand(.nav, @intCast(c), "frag", out);
                        } else if (n.kind == .list) {
                            const rows = a.list.order.items.len;
                            if (rows > 0) return hand(.item, if (last) @intCast(rows - 1) else 0, "frag", out);
                        }
                    },
                    else => {},
                }
            },
            .item => switch (dir) {
                Nav.parent => return hand(.list, 0, "frag", out),
                Nav.next => if (n.i + 1 < a.list.order.items.len) return hand(.item, n.i + 1, "frag", out),
                Nav.prev => if (n.i > 0) return hand(.item, n.i - 1, "frag", out),
                else => {},
            },
            .nav => {
                const r: ?usize = switch (dir) {
                    Nav.parent => navParent(a, n.i) orelse return hand(.tree, 0, "frag", out),
                    Nav.next => navNext(a, n.i),
                    Nav.prev => navPrev(a, n.i),
                    Nav.first => navChild(a, n.i, false),
                    Nav.last => navChild(a, n.i, true),
                    else => null,
                };
                if (r) |j| return hand(.nav, @intCast(j), "frag", out);
            },
        }
        return S_OK;
    }

    fn runtimeId(p: *Iface, out: *?*SAFEARRAY) callconv(.winapi) HRESULT {
        const n = U.node(p);
        out.* = null;
        // 窗口里的顶层元素返回 NULL，由系统用窗口句柄生成
        if (n.kind == .root) return S_OK;
        if (n.live() == null) return UIA_E_ELEMENTNOTAVAILABLE;
        const gen: u32 = switch (n.kind) {
            .item => n.gen,
            .nav => n.gen,
            else => 0,
        };
        const ids = [4]i32{ UiaAppendRuntimeId, @backingInt(n.kind), @bitCast(n.i), @bitCast(gen) };
        const create = P.SafeArrayCreateVector.get() orelse return E_FAIL;
        const put = P.SafeArrayPutElement.get() orelse return E_FAIL;
        const sa = create(VT_I4, 0, ids.len) orelse return E_OUTOFMEMORY;
        for (&ids, 0..) |*v, k| {
            const ix: i32 = @intCast(k);
            _ = put(sa, &ix, v);
        }
        out.* = sa;
        return S_OK;
    }

    fn bounds(p: *Iface, out: *UiaRect) callconv(.winapi) HRESULT {
        const n = U.node(p);
        out.* = .{ .left = 0, .top = 0, .width = 0, .height = 0 };
        const a = n.live() orelse return UIA_E_ELEMENTNOTAVAILABLE;
        if (visibleRect(a, n)) |r| out.* = toScreen(a, r);
        return S_OK;
    }

    fn embedded(_: *Iface, out: *?*SAFEARRAY) callconv(.winapi) HRESULT {
        out.* = null;
        return S_OK;
    }

    fn setFocus(p: *Iface) callconv(.winapi) HRESULT {
        const n = U.node(p);
        const a = n.live() orelse return UIA_E_ELEMENTNOTAVAILABLE;
        _ = win32.SetFocus(a.hwnd);
        if (n.kind == .item) {
            a.focus = n.i;
            a.ensureVisible();
            a.invalidate();
        }
        return S_OK;
    }

    fn fragmentRoot(p: *Iface, out: *?*anyopaque) callconv(.winapi) HRESULT {
        _ = p;
        return handRoot("froot", out);
    }

    const vtbl = U.head ++ [_]*const anyopaque{ @ptrCast(&navigate), @ptrCast(&runtimeId), @ptrCast(&bounds), @ptrCast(&embedded), @ptrCast(&setFocus), @ptrCast(&fragmentRoot) };
};

// ---------------------------------------------------------------- IRawElementProviderFragmentRoot

const FragmentRoot = struct {
    const U = Unknown("froot");

    fn fromPoint(_: *Iface, x: f64, y: f64, out: *?*anyopaque) callconv(.winapi) HRESULT {
        out.* = null;
        const a = app orelse return UIA_E_ELEMENTNOTAVAILABLE;
        var pt: win32.POINT = .{ .x = @intFromFloat(@floor(x)), .y = @intFromFloat(@floor(y)) };
        _ = win32.ScreenToClient(a.hwnd, &pt);
        const s: f32 = 96.0 / a.dpi;
        const hit = a.hitTest(@as(f32, @floatFromInt(pt.x)) * s, @as(f32, @floatFromInt(pt.y)) * s);
        fingerprints(a);
        return switch (hit) {
            .button => |b| hand(.button, @backingInt(b), "frag", out),
            .address, .crumb, .crumb_chev, .crumb_overflow => hand(.address, 0, "frag", out),
            .nav_row, .nav_toggle => |i| hand(.nav, i, "frag", out),
            .nav_blank, .nav_scrollbar => hand(.tree, 0, "frag", out),
            .row => |r| hand(.item, r, "frag", out),
            .list_blank, .scrollbar, .group, .header, .header_split, .header_drop => hand(.list, 0, "frag", out),
            // 其余（标签栏、命令栏、状态栏…）先当作窗口本身
            else => S_OK,
        };
    }

    fn getFocus(_: *Iface, out: *?*anyopaque) callconv(.winapi) HRESULT {
        out.* = null;
        const a = app orelse return UIA_E_ELEMENTNOTAVAILABLE;
        if (!listHasFocus(a)) return S_OK;
        fingerprints(a);
        if (a.focus) |r| if (r < a.list.order.items.len) return hand(.item, r, "frag", out);
        return hand(.list, 0, "frag", out);
    }

    const vtbl = U.head ++ [_]*const anyopaque{ @ptrCast(&fromPoint), @ptrCast(&getFocus) };
};

// ---------------------------------------------------------------- 控件模式

fn post(a: *App, action: Action, lp: usize) void {
    _ = win32.PostMessageW(a.hwnd, WM_UIA, @backingInt(action), @bitCast(lp));
}

const Invoke = struct {
    const U = Unknown("invoke");

    fn invoke(p: *Iface) callconv(.winapi) HRESULT {
        const n = U.node(p);
        const a = n.live() orelse return UIA_E_ELEMENTNOTAVAILABLE;
        switch (n.kind) {
            .button => {
                if (!a.buttonEnabled(@fromBackingInt(@intCast(n.i)))) return UIA_E_ELEMENTNOTENABLED;
                post(a, .button, n.i);
            },
            .item => {
                posted_gen = list_gen;
                post(a, .open_row, n.i);
            },
            .nav => {
                posted_gen = nav_gen;
                post(a, .open_nav, n.i);
            },
            else => return UIA_E_INVALIDOPERATION,
        }
        return S_OK;
    }

    const vtbl = U.head ++ [_]*const anyopaque{@ptrCast(&invoke)};
};

const Selection = struct {
    const U = Unknown("selection");

    fn getSelection(p: *Iface, out: *?*SAFEARRAY) callconv(.winapi) HRESULT {
        const n = U.node(p);
        out.* = null;
        const a = n.live() orelse return UIA_E_ELEMENTNOTAVAILABLE;
        const create = P.SafeArrayCreateVector.get() orelse return E_FAIL;
        const put = P.SafeArrayPutElement.get() orelse return E_FAIL;
        const order = a.list.order.items;
        var count: u32 = 0;
        for (order) |idx| {
            if (idx < a.selected.bit_length and a.selected.isSet(idx)) count += 1;
        }
        const sa = create(VT_UNKNOWN, 0, count) orelse return E_OUTOFMEMORY;
        var k: i32 = 0;
        for (order, 0..) |idx, row| {
            if (!(idx < a.selected.bit_length and a.selected.isSet(idx))) continue;
            const e = Node.new(.item, @intCast(row)) orelse break;
            // SafeArrayPutElement 对 VT_UNKNOWN 自己 AddRef，这里的那一份放掉
            _ = put(sa, &k, &e.simple);
            _ = e.release();
            k += 1;
        }
        out.* = sa;
        return S_OK;
    }

    fn canMulti(_: *Iface, out: *i32) callconv(.winapi) HRESULT {
        out.* = 1;
        return S_OK;
    }

    fn required(_: *Iface, out: *i32) callconv(.winapi) HRESULT {
        out.* = 0;
        return S_OK;
    }

    const vtbl = U.head ++ [_]*const anyopaque{ @ptrCast(&getSelection), @ptrCast(&canMulti), @ptrCast(&required) };
};

const SelectionItem = struct {
    const U = Unknown("sel_item");

    fn select(p: *Iface) callconv(.winapi) HRESULT {
        const n = U.node(p);
        const a = n.live() orelse return UIA_E_ELEMENTNOTAVAILABLE;
        a.selectOnly(n.i);
        a.ensureVisible();
        a.invalidate();
        return S_OK;
    }

    fn add(p: *Iface) callconv(.winapi) HRESULT {
        return setSelected(p, true);
    }

    fn remove(p: *Iface) callconv(.winapi) HRESULT {
        return setSelected(p, false);
    }

    fn setSelected(p: *Iface, on: bool) HRESULT {
        const n = U.node(p);
        const a = n.live() orelse return UIA_E_ELEMENTNOTAVAILABLE;
        if (n.idx >= a.selected.bit_length) return E_FAIL;
        a.selected.setValue(n.idx, on);
        a.invalidate();
        return S_OK;
    }

    fn isSelected(p: *Iface, out: *i32) callconv(.winapi) HRESULT {
        const n = U.node(p);
        out.* = 0;
        const a = n.live() orelse return UIA_E_ELEMENTNOTAVAILABLE;
        if (n.idx < a.selected.bit_length and a.selected.isSet(n.idx)) out.* = 1;
        return S_OK;
    }

    fn container(p: *Iface, out: *?*anyopaque) callconv(.winapi) HRESULT {
        const n = U.node(p);
        out.* = null;
        if (n.live() == null) return UIA_E_ELEMENTNOTAVAILABLE;
        return hand(.list, 0, "simple", out);
    }

    const vtbl = U.head ++ [_]*const anyopaque{ @ptrCast(&select), @ptrCast(&add), @ptrCast(&remove), @ptrCast(&isSelected), @ptrCast(&container) };
};

const ScrollItem = struct {
    const U = Unknown("scroll_item");

    fn scrollIntoView(p: *Iface) callconv(.winapi) HRESULT {
        const n = U.node(p);
        const a = n.live() orelse return UIA_E_ELEMENTNOTAVAILABLE;
        switch (n.kind) {
            .item => {
                a.focus = n.i;
                a.ensureVisible();
            },
            .nav => navpane.scrollTo(a, n.i),
            else => {},
        }
        a.invalidate();
        return S_OK;
    }

    const vtbl = U.head ++ [_]*const anyopaque{@ptrCast(&scrollIntoView)};
};

const Value = struct {
    const U = Unknown("value");

    fn setValue(p: *Iface, s: ?[*:0]const u16) callconv(.winapi) HRESULT {
        const n = U.node(p);
        const a = n.live() orelse return UIA_E_ELEMENTNOTAVAILABLE;
        const text = std.mem.span(s orelse return E_INVALIDARG);
        const t = gpa.create(Text) catch return E_OUTOFMEMORY;
        t.s = gpa.dupe(u16, text) catch {
            gpa.destroy(t);
            return E_OUTOFMEMORY;
        };
        post(a, .address, @intFromPtr(t));
        return S_OK;
    }

    fn getValue(p: *Iface, out: *?BSTR) callconv(.winapi) HRESULT {
        const n = U.node(p);
        out.* = null;
        const a = n.live() orelse return UIA_E_ELEMENTNOTAVAILABLE;
        var db: [@import("core").path.max_len]u16 = undefined;
        out.* = bstr(@import("address.zig").displayPath(&db, a.path.items)) orelse return E_OUTOFMEMORY;
        return S_OK;
    }

    fn readOnly(_: *Iface, out: *i32) callconv(.winapi) HRESULT {
        out.* = 0;
        return S_OK;
    }

    const vtbl = U.head ++ [_]*const anyopaque{ @ptrCast(&setValue), @ptrCast(&getValue), @ptrCast(&readOnly) };
};

const ExpandCollapse = struct {
    const U = Unknown("expand");

    fn set(p: *Iface, open: bool) HRESULT {
        const n = U.node(p);
        const a = n.live() orelse return UIA_E_ELEMENTNOTAVAILABLE;
        const node = navNodes(a)[n.i];
        if (!navpane.canExpand(node)) return UIA_E_INVALIDOPERATION;
        if (node.expanded == open and node.pending_scan == null) return S_OK;
        a.nav.toggle(a.gpa, n.i) catch return E_FAIL;
        navpane.clampScroll(a);
        a.invalidate();
        return S_OK;
    }

    fn expand(p: *Iface) callconv(.winapi) HRESULT {
        return set(p, true);
    }

    fn collapse(p: *Iface) callconv(.winapi) HRESULT {
        return set(p, false);
    }

    fn state(p: *Iface, out: *i32) callconv(.winapi) HRESULT {
        const n = U.node(p);
        out.* = ExpandCollapseState.leaf;
        const a = n.live() orelse return UIA_E_ELEMENTNOTAVAILABLE;
        const node = navNodes(a)[n.i];
        if (navpane.canExpand(node)) out.* = if (node.expanded) ExpandCollapseState.expanded else ExpandCollapseState.collapsed;
        return S_OK;
    }

    const vtbl = U.head ++ [_]*const anyopaque{ @ptrCast(&expand), @ptrCast(&collapse), @ptrCast(&state) };
};

// ---------------------------------------------------------------- 和窗口的接口

/// WM_GETOBJECT：UIA 来要根元素时交出去；别的（MSAA 的 OBJID_CLIENT 等）返回 null，照常交给 DefWindowProc。
pub fn onGetObject(a: *App, wp: win32.WPARAM, lp: win32.LPARAM) ?win32.LRESULT {
    if (lp != root_object_id) return null;
    const f = P.ReturnRawElementProvider.get() orelse return null;
    app = a;
    if (root == null) root = Node.new(.root, 0);
    const r = root orelse return null;
    fingerprints(a);
    return f(a.hwnd, wp, lp, &r.simple);
}

/// 画完一帧：列表或焦点变了就告诉 UIA（只在有人听的时候）。
pub fn sync(a: *App) void {
    if (root == null or !listening()) return;
    const old_list = list_gen;
    fingerprints(a);
    if (list_gen != old_list) {
        if (Node.new(.list, 0)) |n| {
            defer _ = n.release();
            if (P.RaiseStructureChangedEvent.get()) |f| {
                var ids = [4]i32{ UiaAppendRuntimeId, @backingInt(Kind.list), 0, 0 };
                _ = f(&n.simple, StructureChangeType_ChildrenInvalidated, &ids, ids.len);
            }
        }
    }
    const now: ?[3]u32 = if (listHasFocus(a)) blk: {
        const r = a.focus orelse break :blk .{ std.math.maxInt(u32), 0, list_gen };
        if (r >= a.list.order.items.len) break :blk null;
        break :blk .{ r, a.list.order.items[r], list_gen };
    } else null;
    if (now == null) {
        last_focus = null;
        return;
    }
    if (last_focus != null and std.mem.eql(u32, &last_focus.?, &now.?)) return;
    last_focus = now;
    const raise = P.RaiseAutomationEvent.get() orelse return;
    const n = (if (now.?[0] == std.math.maxInt(u32)) Node.new(.list, 0) else Node.new(.item, now.?[0])) orelse return;
    defer _ = n.release();
    _ = raise(&n.simple, Event.focus_changed);
}

/// WM_UIA：Invoke / SetValue 排队过来的操作。
pub fn onAction(a: *App, wp: win32.WPARAM, lp: win32.LPARAM) void {
    const v: usize = @bitCast(lp);
    switch (@as(Action, @fromBackingInt(@intCast(wp)))) {
        .button => if (v < 4) a.pressButton(@fromBackingInt(@intCast(v))) catch |e| a.report(e),
        .open_row => {
            fingerprints(a);
            if (posted_gen != list_gen or v >= a.list.order.items.len) return;
            a.selectOnly(@intCast(v));
            a.openFocused();
        },
        .open_nav => {
            fingerprints(a);
            if (posted_gen != nav_gen or v >= a.nav.nodes.items.len) return;
            navpane.onMouseDown(a, .{ .nav_row = @intCast(v) });
        },
        .address => {
            const t: *Text = @ptrFromInt(v);
            defer {
                gpa.free(t.s);
                gpa.destroy(t);
            }
            const address = @import("address.zig");
            address.commit(a, t.s);
        },
    }
    a.invalidate();
}

/// 窗口销毁：所有元素失效，让 UIA 放掉对根元素的引用。
pub fn shutdown(a: *App) void {
    if (app != a) return;
    app = null;
    if (root) |r| {
        if (P.DisconnectProvider.get()) |f| _ = f(&r.simple);
        if (P.ReturnRawElementProvider.get()) |f| _ = f(a.hwnd, 0, 0, null);
        _ = r.release();
    }
    root = null;
}

test "VARIANT 和 UiaRect 的大小" {
    try std.testing.expectEqual(24, @sizeOf(VARIANT));
    try std.testing.expectEqual(32, @sizeOf(UiaRect));
}
