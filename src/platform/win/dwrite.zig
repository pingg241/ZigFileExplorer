//! DirectWrite 绑定（只包含用到的部分）。
//! 槽位号来自 Zig 自带的 lib/libc/include/any-windows-any/dwrite.h 中 `IDWriteFactoryVtbl` /
//! `IDWriteTextFormatVtbl` 的成员顺序。

const std = @import("std");
const com = @import("com.zig");
const HRESULT = com.HRESULT;

pub const FACTORY_TYPE_SHARED = 0;
pub const FONT_WEIGHT_NORMAL = 400;
pub const FONT_WEIGHT_SEMI_BOLD = 600;
pub const FONT_STYLE_NORMAL = 0;
pub const FONT_STRETCH_NORMAL = 5;
pub const TEXT_ALIGNMENT_LEADING = 0;
pub const TEXT_ALIGNMENT_TRAILING = 1;
pub const TEXT_ALIGNMENT_CENTER = 2;
pub const PARAGRAPH_ALIGNMENT_NEAR = 0;
pub const PARAGRAPH_ALIGNMENT_CENTER = 2;
pub const WORD_WRAPPING_WRAP = 0;
pub const WORD_WRAPPING_EMERGENCY_BREAK = 2;
pub const WORD_WRAPPING_NO_WRAP = 1;
pub const TRIMMING_GRANULARITY_CHARACTER = 1;

pub const Trimming = extern struct {
    granularity: u32,
    delimiter: u32 = 0,
    delimiterCount: u32 = 0,
};

/// dwrite.h: DEFINE_GUID(IID_IDWriteFactory, 0xb859ee5a, 0xd838, 0x4b5b, 0xa2,0xe8, 0x1a,0xdc,0x7d,0x93,0xdb,0x48)
pub const IID_IDWriteFactory: com.GUID = .{
    .Data1 = 0xb859ee5a,
    .Data2 = 0xd838,
    .Data3 = 0x4b5b,
    .Data4 = .{ 0xa2, 0xe8, 0x1a, 0xdc, 0x7d, 0x93, 0xdb, 0x48 },
};

extern "dwrite" fn DWriteCreateFactory(factoryType: u32, iid: *const com.GUID, factory: *?*anyopaque) callconv(.winapi) HRESULT;

pub const InlineObject = opaque {
    pub fn release(self: *InlineObject) void {
        com.release(self);
    }
};

/// IDWriteFontCollection
pub const FontCollection = opaque {
    pub fn release(self: *FontCollection) void {
        com.release(self);
    }
    /// 槽位 5：FindFamilyName
    pub fn findFamilyName(self: *FontCollection, family: [*:0]const u16) bool {
        var index: u32 = 0;
        var exists: i32 = 0;
        const hr = com.call(fn (*FontCollection, [*:0]const u16, *u32, *i32) callconv(.winapi) HRESULT, self, 5, .{ family, &index, &exists });
        return hr >= 0 and exists != 0;
    }
};

pub const Factory = opaque {
    pub fn create() com.Error!*Factory {
        var out: ?*anyopaque = null;
        try com.check(DWriteCreateFactory(FACTORY_TYPE_SHARED, &IID_IDWriteFactory, &out));
        return @ptrCast(out.?);
    }

    pub fn release(self: *Factory) void {
        com.release(self);
    }

    /// 槽位 3：GetSystemFontCollection
    pub fn getSystemFontCollection(self: *Factory) com.Error!*FontCollection {
        var out: ?*FontCollection = null;
        try com.check(com.call(fn (*Factory, *?*FontCollection, i32) callconv(.winapi) HRESULT, self, 3, .{ &out, 0 }));
        return out.?;
    }

    /// 系统里有没有这个字体家族（例如 Windows 11 才自带的 “Segoe UI Variable Text”）。
    pub fn hasFamily(self: *Factory, family: [*:0]const u16) bool {
        const fc = self.getSystemFontCollection() catch return false;
        defer fc.release();
        return fc.findFamilyName(family);
    }

    /// 槽位 15：CreateTextFormat
    pub fn createTextFormat(self: *Factory, family: [*:0]const u16, weight: u32, size: f32, locale: [*:0]const u16) com.Error!*TextFormat {
        var out: ?*TextFormat = null;
        try com.check(com.call(
            fn (*Factory, [*:0]const u16, ?*anyopaque, u32, u32, u32, f32, [*:0]const u16, *?*TextFormat) callconv(.winapi) HRESULT,
            self,
            15,
            .{ family, null, weight, FONT_STYLE_NORMAL, FONT_STRETCH_NORMAL, size, locale, &out },
        ));
        return out.?;
    }

    /// 槽位 18：CreateTextLayout
    pub fn createTextLayout(self: *Factory, text: []const u16, format: *TextFormat, max_w: f32, max_h: f32) com.Error!*TextLayout {
        var out: ?*TextLayout = null;
        try com.check(com.call(
            fn (*Factory, [*]const u16, u32, *TextFormat, f32, f32, *?*TextLayout) callconv(.winapi) HRESULT,
            self,
            18,
            .{ text.ptr, @as(u32, @intCast(text.len)), format, max_w, max_h, &out },
        ));
        return out.?;
    }

    /// 一行文字的宽度（DIP，含结尾空格）。失败时按每字 7 DIP 估算。
    pub fn measure(self: *Factory, text: []const u16, format: *TextFormat) f32 {
        const fallback = @as(f32, @floatFromInt(text.len)) * 7;
        const layout = self.createTextLayout(text, format, 100000, 100) catch return fallback;
        defer layout.release();
        const m = layout.getMetrics() catch return fallback;
        return m.widthIncludingTrailingWhitespace;
    }

    /// 槽位 20：CreateEllipsisTrimmingSign
    pub fn createEllipsisTrimmingSign(self: *Factory, format: *TextFormat) com.Error!*InlineObject {
        var out: ?*InlineObject = null;
        try com.check(com.call(fn (*Factory, *TextFormat, *?*InlineObject) callconv(.winapi) HRESULT, self, 20, .{ format, &out }));
        return out.?;
    }
};

pub const TextMetrics = extern struct {
    left: f32,
    top: f32,
    width: f32,
    widthIncludingTrailingWhitespace: f32,
    height: f32,
    layoutWidth: f32,
    layoutHeight: f32,
    maxBidiReorderingDepth: u32,
    lineCount: u32,
};

/// IDWriteTextLayout（继承 IDWriteTextFormat 的 25 个槽位）。
pub const TextLayout = opaque {
    pub fn release(self: *TextLayout) void {
        com.release(self);
    }
    /// 槽位 60：GetMetrics（mingw-w64 dwrite.h 的 IDWriteTextLayoutVtbl 第 61 个成员）
    pub fn getMetrics(self: *TextLayout) com.Error!TextMetrics {
        var m: TextMetrics = undefined;
        try com.check(com.call(fn (*TextLayout, *TextMetrics) callconv(.winapi) HRESULT, self, 60, .{&m}));
        return m;
    }
};

pub const TextFormat = opaque {
    const Self = @This();

    pub fn release(self: *Self) void {
        com.release(self);
    }
    /// 槽位 3
    pub fn setTextAlignment(self: *Self, a: u32) com.Error!void {
        try com.check(com.call(fn (*Self, u32) callconv(.winapi) HRESULT, self, 3, .{a}));
    }
    /// 槽位 4
    pub fn setParagraphAlignment(self: *Self, a: u32) com.Error!void {
        try com.check(com.call(fn (*Self, u32) callconv(.winapi) HRESULT, self, 4, .{a}));
    }
    /// 槽位 5
    pub fn setWordWrapping(self: *Self, w: u32) com.Error!void {
        try com.check(com.call(fn (*Self, u32) callconv(.winapi) HRESULT, self, 5, .{w}));
    }
    /// 槽位 9
    pub fn setTrimming(self: *Self, t: Trimming, sign: ?*InlineObject) com.Error!void {
        try com.check(com.call(fn (*Self, *const Trimming, ?*InlineObject) callconv(.winapi) HRESULT, self, 9, .{ &t, sign }));
    }
};
