//! Direct2D 绑定（只包含用到的部分）。
//! 槽位号来自 Zig 自带的 lib/libc/include/any-windows-any/d2d1.h 中 C 版 `*Vtbl` 结构体的成员顺序。
//!
//! 为什么用 Direct2D + DirectWrite 而不是 GDI：GPU 合成、按 DPI 缩放的矢量绘制、
//! 子像素/灰度抗锯齿文本，滚动时整帧重绘也只是几百个绘制命令；GDI 文本是 CPU 光栅化，
//! 而且在高 DPI 下需要自己处理大量缩放细节。

const std = @import("std");
const com = @import("com.zig");
const dwrite = @import("dwrite.zig");
const HWND = std.os.windows.HWND;
const HRESULT = com.HRESULT;

pub const ColorF = extern struct {
    r: f32,
    g: f32,
    b: f32,
    a: f32 = 1,

    pub fn rgb(comptime hex: u24) ColorF {
        return .{
            .r = @as(f32, @floatFromInt((hex >> 16) & 0xff)) / 255.0,
            .g = @as(f32, @floatFromInt((hex >> 8) & 0xff)) / 255.0,
            .b = @as(f32, @floatFromInt(hex & 0xff)) / 255.0,
        };
    }

    pub fn rgba(comptime hex: u24, comptime a: f32) ColorF {
        var c = rgb(hex);
        c.a = a;
        return c;
    }

    /// 运行时才知道的颜色（系统强调色）。
    pub fn fromHex(hex: u32, a: f32) ColorF {
        return .{
            .r = @as(f32, @floatFromInt((hex >> 16) & 0xff)) / 255.0,
            .g = @as(f32, @floatFromInt((hex >> 8) & 0xff)) / 255.0,
            .b = @as(f32, @floatFromInt(hex & 0xff)) / 255.0,
            .a = a,
        };
    }
};
pub const RectF = extern struct { left: f32, top: f32, right: f32, bottom: f32 };
pub const Point2F = extern struct { x: f32, y: f32 };
pub const SizeU = extern struct { width: u32, height: u32 };
pub const RoundedRect = extern struct { rect: RectF, radiusX: f32, radiusY: f32 };
pub const Ellipse = extern struct { point: Point2F, radiusX: f32, radiusY: f32 };
pub const PixelFormat = extern struct { format: u32 = 0, alphaMode: u32 = 0 }; // DXGI_FORMAT_UNKNOWN, D2D1_ALPHA_MODE_UNKNOWN

pub const RenderTargetProperties = extern struct {
    type: u32 = 0, // D2D1_RENDER_TARGET_TYPE_DEFAULT
    pixelFormat: PixelFormat = .{},
    dpiX: f32 = 0,
    dpiY: f32 = 0,
    usage: u32 = 0, // D2D1_RENDER_TARGET_USAGE_NONE
    minLevel: u32 = 0, // D2D1_FEATURE_LEVEL_DEFAULT
};

pub const HwndRenderTargetProperties = extern struct {
    hwnd: HWND,
    pixelSize: SizeU,
    presentOptions: u32,
};

pub const PRESENT_OPTIONS_NONE = 0x0;
pub const FACTORY_TYPE_SINGLE_THREADED = 0;
pub const ANTIALIAS_MODE_PER_PRIMITIVE = 0;
pub const TEXT_ANTIALIAS_MODE_CLEARTYPE = 1;
pub const ANTIALIAS_MODE_ALIASED = 1;
pub const TEXT_ANTIALIAS_MODE_DEFAULT = 0;
pub const TEXT_ANTIALIAS_MODE_GRAYSCALE = 2;
pub const DRAW_TEXT_OPTIONS_NONE = 0x0;
pub const DRAW_TEXT_OPTIONS_CLIP = 0x2;
pub const DRAW_TEXT_OPTIONS_ENABLE_COLOR_FONT = 0x4; // Windows 8.1+，用于彩色 emoji 文件名
pub const DWRITE_MEASURING_MODE_NATURAL = 0;

/// d2derr.h: D2DERR_RECREATE_TARGET = 0x8899000C（设备丢失，需重建渲染目标）
pub const ERR_RECREATE_TARGET: HRESULT = @bitCast(@as(u32, 0x8899000C));

/// d2d1.h: DEFINE_GUID(IID_ID2D1Factory, 0x06152247,0x6f50,0x465a,0x92,0x45,0x11,0x8b,0xfd,0x3b,0x60,0x07)
pub const IID_ID2D1Factory: com.GUID = .{
    .Data1 = 0x06152247,
    .Data2 = 0x6f50,
    .Data3 = 0x465a,
    .Data4 = .{ 0x92, 0x45, 0x11, 0x8b, 0xfd, 0x3b, 0x60, 0x07 },
};

extern "d2d1" fn D2D1CreateFactory(
    factoryType: u32,
    riid: *const com.GUID,
    pFactoryOptions: ?*const anyopaque,
    ppIFactory: *?*anyopaque,
) callconv(.winapi) HRESULT;

pub const Factory = opaque {
    pub fn create() com.Error!*Factory {
        var out: ?*anyopaque = null;
        try com.check(D2D1CreateFactory(FACTORY_TYPE_SINGLE_THREADED, &IID_ID2D1Factory, null, &out));
        return @ptrCast(out.?);
    }

    pub fn release(self: *Factory) void {
        com.release(self);
    }

    /// 槽位 14：CreateHwndRenderTarget
    pub fn createHwndRenderTarget(self: *Factory, rt: *const RenderTargetProperties, hrt: *const HwndRenderTargetProperties) com.Error!*HwndRenderTarget {
        var out: ?*HwndRenderTarget = null;
        try com.check(com.call(fn (*Factory, *const RenderTargetProperties, *const HwndRenderTargetProperties, *?*HwndRenderTarget) callconv(.winapi) HRESULT, self, 14, .{ rt, hrt, &out }));
        return out.?;
    }
};

pub const Brush = opaque {};

/// D2D1_BITMAP_PROPERTIES（d2d1.h）。
pub const BitmapProperties = extern struct {
    pixelFormat: PixelFormat,
    dpiX: f32 = 0,
    dpiY: f32 = 0,
};
pub const DXGI_FORMAT_B8G8R8A8_UNORM = 87; // dxgiformat.h 0x57
pub const ALPHA_MODE_PREMULTIPLIED = 1;
pub const BITMAP_INTERPOLATION_MODE_NEAREST_NEIGHBOR = 0;
pub const BITMAP_INTERPOLATION_MODE_LINEAR = 1;

pub const Bitmap = opaque {
    pub fn release(self: *Bitmap) void {
        com.release(self);
    }
};

pub const SolidColorBrush = opaque {
    pub fn release(self: *SolidColorBrush) void {
        com.release(self);
    }
    pub fn asBrush(self: *SolidColorBrush) *Brush {
        return @ptrCast(self);
    }
    /// 槽位 8：SetColor（IUnknown 3 + ID2D1Resource 1 + ID2D1Brush 4 之后）
    pub fn setColor(self: *SolidColorBrush, c: ColorF) void {
        com.call(fn (*SolidColorBrush, *const ColorF) callconv(.winapi) void, self, 8, .{&c});
    }
};

/// ID2D1HwndRenderTarget（继承 ID2D1RenderTarget → ID2D1Resource → IUnknown）。
pub const HwndRenderTarget = opaque {
    const Self = @This();

    pub fn release(self: *Self) void {
        com.release(self);
    }

    /// 槽位 8：CreateSolidColorBrush
    pub fn createSolidColorBrush(self: *Self, c: ColorF) com.Error!*SolidColorBrush {
        var out: ?*SolidColorBrush = null;
        try com.check(com.call(fn (*Self, *const ColorF, ?*const anyopaque, *?*SolidColorBrush) callconv(.winapi) HRESULT, self, 8, .{ &c, null, &out }));
        return out.?;
    }

    /// 槽位 4：CreateBitmap（尺寸按值，像素按行跨度给出）
    pub fn createBitmap(self: *Self, size: SizeU, pixels: [*]const u8, pitch: u32, props: *const BitmapProperties) com.Error!*Bitmap {
        var out: ?*Bitmap = null;
        try com.check(com.call(fn (*Self, SizeU, [*]const u8, u32, *const BitmapProperties, *?*Bitmap) callconv(.winapi) HRESULT, self, 4, .{ size, pixels, pitch, props, &out }));
        return out.?;
    }

    /// 槽位 26：DrawBitmap
    pub fn drawBitmap(self: *Self, bmp: *Bitmap, dest: RectF, opacity: f32, interpolation: u32) void {
        com.call(fn (*Self, *Bitmap, *const RectF, f32, u32, ?*const RectF) callconv(.winapi) void, self, 26, .{ bmp, &dest, opacity, interpolation, null });
    }

    /// 槽位 15：DrawLine（点按值传递）
    pub fn drawLine(self: *Self, p0: Point2F, p1: Point2F, brush: *Brush, width: f32) void {
        com.call(fn (*Self, Point2F, Point2F, *Brush, f32, ?*anyopaque) callconv(.winapi) void, self, 15, .{ p0, p1, brush, width, null });
    }

    /// 槽位 16：DrawRectangle
    pub fn drawRectangle(self: *Self, r: RectF, brush: *Brush, width: f32) void {
        com.call(fn (*Self, *const RectF, *Brush, f32, ?*anyopaque) callconv(.winapi) void, self, 16, .{ &r, brush, width, null });
    }

    /// 槽位 17：FillRectangle
    pub fn fillRectangle(self: *Self, r: RectF, brush: *Brush) void {
        com.call(fn (*Self, *const RectF, *Brush) callconv(.winapi) void, self, 17, .{ &r, brush });
    }

    /// 槽位 18：DrawRoundedRectangle
    pub fn drawRoundedRectangle(self: *Self, r: RoundedRect, brush: *Brush, width: f32) void {
        com.call(fn (*Self, *const RoundedRect, *Brush, f32, ?*anyopaque) callconv(.winapi) void, self, 18, .{ &r, brush, width, null });
    }

    /// 槽位 19：FillRoundedRectangle
    pub fn fillRoundedRectangle(self: *Self, r: RoundedRect, brush: *Brush) void {
        com.call(fn (*Self, *const RoundedRect, *Brush) callconv(.winapi) void, self, 19, .{ &r, brush });
    }

    /// 槽位 21：FillEllipse
    pub fn fillEllipse(self: *Self, e: Ellipse, brush: *Brush) void {
        com.call(fn (*Self, *const Ellipse, *Brush) callconv(.winapi) void, self, 21, .{ &e, brush });
    }

    /// 槽位 27：DrawText
    pub fn drawText(self: *Self, text: []const u16, format: *dwrite.TextFormat, rect: RectF, brush: *Brush, options: u32) void {
        com.call(
            fn (*Self, [*]const u16, u32, *dwrite.TextFormat, *const RectF, *Brush, u32, u32) callconv(.winapi) void,
            self,
            27,
            .{ text.ptr, @as(u32, @intCast(text.len)), format, &rect, brush, options, DWRITE_MEASURING_MODE_NATURAL },
        );
    }

    /// 槽位 28：DrawTextLayout（原点按值传递；d2d1.h 里紧跟 DrawText）
    pub fn drawTextLayout(self: *Self, origin: Point2F, layout: *dwrite.TextLayout, brush: *Brush, options: u32) void {
        com.call(fn (*Self, Point2F, *dwrite.TextLayout, *Brush, u32) callconv(.winapi) void, self, 28, .{ origin, layout, brush, options });
    }

    /// 槽位 32：SetAntialiasMode
    pub fn setAntialiasMode(self: *Self, mode: u32) void {
        com.call(fn (*Self, u32) callconv(.winapi) void, self, 32, .{mode});
    }

    /// 槽位 34：SetTextAntialiasMode
    pub fn setTextAntialiasMode(self: *Self, mode: u32) void {
        com.call(fn (*Self, u32) callconv(.winapi) void, self, 34, .{mode});
    }

    /// 槽位 45：PushAxisAlignedClip
    pub fn pushClip(self: *Self, r: RectF) void {
        com.call(fn (*Self, *const RectF, u32) callconv(.winapi) void, self, 45, .{ &r, ANTIALIAS_MODE_ALIASED });
    }

    /// 槽位 46：PopAxisAlignedClip
    pub fn popClip(self: *Self) void {
        com.call(fn (*Self) callconv(.winapi) void, self, 46, .{});
    }

    /// 槽位 47：Clear
    pub fn clear(self: *Self, c: ColorF) void {
        com.call(fn (*Self, *const ColorF) callconv(.winapi) void, self, 47, .{&c});
    }

    /// 槽位 48：BeginDraw
    pub fn beginDraw(self: *Self) void {
        com.call(fn (*Self) callconv(.winapi) void, self, 48, .{});
    }

    /// 槽位 49：EndDraw。返回原始 HRESULT，调用方需要单独处理 ERR_RECREATE_TARGET。
    pub fn endDraw(self: *Self) HRESULT {
        return com.call(fn (*Self, ?*u64, ?*u64) callconv(.winapi) HRESULT, self, 49, .{ null, null });
    }

    /// 槽位 51：SetDpi
    pub fn setDpi(self: *Self, dpi_x: f32, dpi_y: f32) void {
        com.call(fn (*Self, f32, f32) callconv(.winapi) void, self, 51, .{ dpi_x, dpi_y });
    }

    /// 槽位 58：ID2D1HwndRenderTarget::Resize
    pub fn resize(self: *Self, size: SizeU) com.Error!void {
        try com.check(com.call(fn (*Self, *const SizeU) callconv(.winapi) HRESULT, self, 58, .{&size}));
    }
};
