//! 资源管理器按“大小”（以及“时长”）分组时用的档位，直接问系统的属性系统要（System.Size、
//! System.Media.Duration 的属性描述里定义的枚举区间：每档的下限和本地化好的名字，资源管理器分组、
//! 搜索框筛选菜单都用这份定义）。只在第一次按它分组时问一次。
//!
//! 文档：PSGetPropertyDescription、IPropertyDescription::GetEnumTypeList、IPropertyEnumType
//!   https://learn.microsoft.com/windows/win32/api/propsys/nf-propsys-psgetpropertydescription
//!   https://learn.microsoft.com/windows/win32/api/propsys/nf-propsys-ipropertydescription-getenumtypelist
//! 槽位按 Zig 自带 mingw-w64 的 propsys.h 数（含 IUnknown 的 3 个）：
//!   IPropertyDescription：GetEnumTypeList 20
//!   IPropertyEnumTypeList：GetCount 3、GetAt 4
//!   IPropertyEnumType：GetEnumType 3、GetValue 4、GetRangeMinValue 5、GetRangeSetValue 6、GetDisplayText 7

const std = @import("std");
const core = @import("core");
const com = @import("com.zig");
const win32 = @import("win32.zig");

const GUID = com.GUID;
const HRESULT = com.HRESULT;

pub const PROPERTYKEY = extern struct { fmtid: GUID, pid: u32 };
/// propkey.h：PKEY_Size = {B725F130-47EF-101A-A5F1-02608C9EEBAC}, 12
pub const PKEY_Size: PROPERTYKEY = .{ .fmtid = GUID.parse("{b725f130-47ef-101a-a5f1-02608c9eebac}"), .pid = 12 };
/// propkey.h：PKEY_Media_Duration = {64440490-4C8B-11D1-8B70-080036B11A03}, 3（单位 100 ns）
pub const PKEY_Media_Duration: PROPERTYKEY = .{ .fmtid = GUID.parse("{64440490-4c8b-11d1-8b70-080036b11a03}"), .pid = 3 };
const IID_IPropertyDescription = GUID.parse("{6f79d558-3e96-4549-a1d1-7d75d2288814}");
const IID_IPropertyEnumTypeList = GUID.parse("{a99400f4-3d84-4557-94ba-1242fb2cc9a6}");
const IID_IPropertyEnumType = GUID.parse("{11e1fbf9-2d56-4a6b-8db3-7cd193a471f2}");

/// PROPENUMTYPE（propsys.h）
const PET_DISCRETEVALUE = 0;
const PET_RANGEDVALUE = 1;
const PET_DEFAULTVALUE = 2;
const PET_ENDRANGE = 3;

/// PROPVARIANT：vt + 3 个保留字 + 联合体（64 位下 16 字节）
const PROPVARIANT = extern struct {
    vt: u16 = 0,
    r1: u16 = 0,
    r2: u16 = 0,
    r3: u16 = 0,
    data: [2]u64 = .{ 0, 0 },
};
comptime {
    if (@sizeOf(usize) == 8) std.debug.assert(@sizeOf(PROPVARIANT) == 24);
}
const VT_EMPTY = 0;
const VT_I4 = 3;
const VT_UI4 = 19;
const VT_I8 = 20;
const VT_UI8 = 21;

extern "propsys" fn PSGetPropertyDescription(*const PROPERTYKEY, *const GUID, *?*anyopaque) callconv(.winapi) HRESULT;
extern "ole32" fn PropVariantClear(*PROPVARIANT) callconv(.winapi) HRESULT;

fn number(v: *const PROPVARIANT) ?u64 {
    return switch (v.vt) {
        VT_UI8, VT_I8 => v.data[0],
        VT_UI4 => @as(u32, @truncate(v.data[0])),
        VT_I4 => @intCast(@max(0, @as(i32, @bitCast(@as(u32, @truncate(v.data[0])))))),
        else => null,
    };
}

/// 读系统的大小档位，名字放进 `arena`。读不到（或格式不认识）返回 null，调用方用 core 里的默认档位。
pub fn sizeRanges(arena: std.mem.Allocator) ?[]core.groups.SizeRange {
    return ranges(arena, &PKEY_Size);
}

/// 任一数值属性在属性描述里定义的分组档位（大小、时长……），下限用属性自己的单位。
pub fn ranges(arena: std.mem.Allocator, key: *const PROPERTYKEY) ?[]core.groups.SizeRange {
    var pd: ?*anyopaque = null;
    if (PSGetPropertyDescription(key, &IID_IPropertyDescription, &pd) < 0 or pd == null) return null;
    defer com.release(pd.?);
    var tl: ?*anyopaque = null;
    if (com.call(fn (*anyopaque, *const GUID, *?*anyopaque) callconv(.winapi) HRESULT, pd.?, 20, .{ &IID_IPropertyEnumTypeList, &tl }) < 0 or tl == null) return null;
    defer com.release(tl.?);
    var count: u32 = 0;
    if (com.call(fn (*anyopaque, *u32) callconv(.winapi) HRESULT, tl.?, 3, .{&count}) < 0 or count == 0 or count > 32) return null;
    var out: std.ArrayList(core.groups.SizeRange) = .empty;
    var i: u32 = 0;
    while (i < count) : (i += 1) {
        var et: ?*anyopaque = null;
        if (com.call(fn (*anyopaque, u32, *const GUID, *?*anyopaque) callconv(.winapi) HRESULT, tl.?, 4, .{ i, &IID_IPropertyEnumType, &et }) < 0 or et == null) return null;
        defer com.release(et.?);
        var kind: i32 = 0;
        if (com.call(fn (*anyopaque, *i32) callconv(.winapi) HRESULT, et.?, 3, .{&kind}) < 0) return null;
        if (kind == PET_ENDRANGE) continue; // 只是上一档的上限
        var v: PROPVARIANT = .{};
        const slot: usize = if (kind == PET_RANGEDVALUE) 5 else 4;
        const hr = switch (slot) {
            5 => com.call(fn (*anyopaque, *PROPVARIANT) callconv(.winapi) HRESULT, et.?, 5, .{&v}),
            else => com.call(fn (*anyopaque, *PROPVARIANT) callconv(.winapi) HRESULT, et.?, 4, .{&v}),
        };
        defer _ = PropVariantClear(&v);
        var text: ?[*:0]u16 = null;
        if (com.call(fn (*anyopaque, *?[*:0]u16) callconv(.winapi) HRESULT, et.?, 7, .{&text}) < 0 or text == null) return null;
        defer win32.CoTaskMemFree(text);
        const label = arena.dupe(u16, std.mem.sliceTo(text.?, 0)) catch return null;
        switch (kind) {
            PET_DISCRETEVALUE => out.append(arena, .{ .min = number(&v) orelse return null, .exact = true, .label = label }) catch return null,
            PET_RANGEDVALUE => out.append(arena, .{ .min = if (hr < 0 or v.vt == VT_EMPTY) 0 else number(&v) orelse return null, .label = label }) catch return null,
            // 默认档（没对上任何区间的）：当成从 0 开始的区间，放最前面由后面的区间覆盖
            PET_DEFAULTVALUE => out.insert(arena, 0, .{ .min = 0, .label = label }) catch return null,
            else => return null,
        }
    }
    if (out.items.len == 0) return null;
    // 按下限排好（同一下限 exact 的在前），sizeRank 要求这样
    std.mem.sort(core.groups.SizeRange, out.items, {}, struct {
        fn lt(_: void, a: core.groups.SizeRange, b: core.groups.SizeRange) bool {
            if (a.min != b.min) return a.min < b.min;
            return a.exact and !b.exact;
        }
    }.lt);
    return out.items;
}
