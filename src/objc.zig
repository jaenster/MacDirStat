//! Minimal Objective-C runtime bridge.
//!
//! On arm64 there is no `objc_msgSend_stret` / `objc_msgSend_fpret`: every
//! message goes through `objc_msgSend`, cast to the callee's real prototype so
//! the normal AAPCS64 rules (sret in x8, HFAs in v0-v3) apply.

const std = @import("std");

pub const Id = ?*anyopaque;
pub const Class = ?*anyopaque;
pub const Sel = ?*anyopaque;
pub const Ivar = ?*anyopaque;
pub const Protocol = ?*anyopaque;
pub const Imp = *const anyopaque;

pub const NSInteger = isize;
pub const NSUInteger = usize;

pub extern "c" fn objc_getClass(name: [*:0]const u8) Class;
pub extern "c" fn objc_getProtocol(name: [*:0]const u8) Protocol;
pub extern "c" fn sel_registerName(name: [*:0]const u8) Sel;
pub extern "c" fn objc_allocateClassPair(superclass: Class, name: [*:0]const u8, extra_bytes: usize) Class;
pub extern "c" fn objc_registerClassPair(cls: Class) void;
pub extern "c" fn class_addMethod(cls: Class, name: Sel, imp: Imp, types: [*:0]const u8) bool;
pub extern "c" fn class_addIvar(cls: Class, name: [*:0]const u8, size: usize, alignment: u8, types: [*:0]const u8) bool;
pub extern "c" fn class_addProtocol(cls: Class, protocol: Protocol) bool;
pub extern "c" fn object_setInstanceVariable(obj: Id, name: [*:0]const u8, value: ?*anyopaque) Ivar;
pub extern "c" fn object_getInstanceVariable(obj: Id, name: [*:0]const u8, out: *?*anyopaque) Ivar;
pub extern "c" fn objc_autoreleasePoolPush() ?*anyopaque;
pub extern "c" fn objc_autoreleasePoolPop(ctx: ?*anyopaque) void;

extern "c" fn objc_msgSend() void;
extern "c" fn objc_msgSendSuper() void;

pub const SuperRef = extern struct {
    receiver: Id,
    super_class: Class,
};

/// Selectors are interned by the runtime; cache per comptime name so the hot
/// paths (drawRect:, outline view data source) don't re-hash a string.
pub fn sel(comptime name: [:0]const u8) Sel {
    const Cache = struct {
        // `key` exists so the struct type captures `name`. Without a reference
        // to the comptime parameter, Zig gives every instantiation the *same*
        // type, so all selectors would share one global slot.
        const key = name;
        var value: Sel = null;
    };
    if (Cache.value == null) Cache.value = sel_registerName(Cache.key.ptr);
    return Cache.value;
}

pub fn getClass(comptime name: [:0]const u8) Class {
    const Cache = struct {
        const key = name;
        var value: Class = null;
    };
    if (Cache.value == null) Cache.value = objc_getClass(Cache.key.ptr);
    return Cache.value;
}

pub fn msgSend(comptime Ret: type, target: anytype, comptime name: [:0]const u8, args: anytype) Ret {
    const T = @TypeOf(target);
    const s = sel(name);
    const fields = @typeInfo(@TypeOf(args)).@"struct".fields;
    const fp = &objc_msgSend;
    return switch (fields.len) {
        0 => @as(*const fn (T, Sel) callconv(.c) Ret, @ptrCast(fp))(target, s),
        1 => @as(*const fn (T, Sel, fields[0].type) callconv(.c) Ret, @ptrCast(fp))(target, s, args[0]),
        2 => @as(*const fn (T, Sel, fields[0].type, fields[1].type) callconv(.c) Ret, @ptrCast(fp))(target, s, args[0], args[1]),
        3 => @as(*const fn (T, Sel, fields[0].type, fields[1].type, fields[2].type) callconv(.c) Ret, @ptrCast(fp))(target, s, args[0], args[1], args[2]),
        4 => @as(*const fn (T, Sel, fields[0].type, fields[1].type, fields[2].type, fields[3].type) callconv(.c) Ret, @ptrCast(fp))(target, s, args[0], args[1], args[2], args[3]),
        5 => @as(*const fn (T, Sel, fields[0].type, fields[1].type, fields[2].type, fields[3].type, fields[4].type) callconv(.c) Ret, @ptrCast(fp))(target, s, args[0], args[1], args[2], args[3], args[4]),
        6 => @as(*const fn (T, Sel, fields[0].type, fields[1].type, fields[2].type, fields[3].type, fields[4].type, fields[5].type) callconv(.c) Ret, @ptrCast(fp))(target, s, args[0], args[1], args[2], args[3], args[4], args[5]),
        else => @compileError("msgSend: too many arguments"),
    };
}

pub fn msgSendSuper(comptime Ret: type, super: *SuperRef, comptime name: [:0]const u8, args: anytype) Ret {
    const s = sel(name);
    const fields = @typeInfo(@TypeOf(args)).@"struct".fields;
    const fp = &objc_msgSendSuper;
    return switch (fields.len) {
        0 => @as(*const fn (*SuperRef, Sel) callconv(.c) Ret, @ptrCast(fp))(super, s),
        1 => @as(*const fn (*SuperRef, Sel, fields[0].type) callconv(.c) Ret, @ptrCast(fp))(super, s, args[0]),
        2 => @as(*const fn (*SuperRef, Sel, fields[0].type, fields[1].type) callconv(.c) Ret, @ptrCast(fp))(super, s, args[0], args[1]),
        else => @compileError("msgSendSuper: too many arguments"),
    };
}

/// `[[Class alloc] init]`
pub fn new(comptime class_name: [:0]const u8) Id {
    const cls = getClass(class_name);
    return msgSend(Id, msgSend(Id, cls, "alloc", .{}), "init", .{});
}

pub fn alloc(comptime class_name: [:0]const u8) Id {
    return msgSend(Id, getClass(class_name), "alloc", .{});
}

pub fn retain(obj: Id) Id {
    return msgSend(Id, obj, "retain", .{});
}

pub fn release(obj: Id) void {
    msgSend(void, obj, "release", .{});
}

pub const AutoreleasePool = struct {
    ctx: ?*anyopaque,

    pub fn begin() AutoreleasePool {
        return .{ .ctx = objc_autoreleasePoolPush() };
    }

    pub fn end(self: AutoreleasePool) void {
        objc_autoreleasePoolPop(self.ctx);
    }
};

// ---------------------------------------------------------------------------
// Geometry
// ---------------------------------------------------------------------------

pub const CGFloat = f64;

pub const CGPoint = extern struct {
    x: CGFloat = 0,
    y: CGFloat = 0,
};

pub const CGSize = extern struct {
    width: CGFloat = 0,
    height: CGFloat = 0,
};

pub const CGRect = extern struct {
    origin: CGPoint = .{},
    size: CGSize = .{},

    pub fn make(x: CGFloat, y: CGFloat, w: CGFloat, h: CGFloat) CGRect {
        return .{ .origin = .{ .x = x, .y = y }, .size = .{ .width = w, .height = h } };
    }

    pub fn contains(self: CGRect, p: CGPoint) bool {
        return p.x >= self.origin.x and p.x < self.origin.x + self.size.width and
            p.y >= self.origin.y and p.y < self.origin.y + self.size.height;
    }
};

pub const NSRange = extern struct {
    location: NSUInteger,
    length: NSUInteger,
};

pub const NSEdgeInsets = extern struct {
    top: CGFloat = 0,
    left: CGFloat = 0,
    bottom: CGFloat = 0,
    right: CGFloat = 0,
};

// ---------------------------------------------------------------------------
// Strings
// ---------------------------------------------------------------------------

pub const NSUTF8StringEncoding: NSUInteger = 4;

/// Autoreleased NSString from a NUL-terminated Zig string.
pub fn str(s: [:0]const u8) Id {
    return msgSend(Id, getClass("NSString"), "stringWithUTF8String:", .{s.ptr});
}

/// Autoreleased NSString from an arbitrary byte slice (no NUL required).
pub fn strLen(s: []const u8) Id {
    return msgSend(Id, getClass("NSString"), "stringWithBytes:length:encoding:", .{
        s.ptr, @as(NSUInteger, s.len), NSUTF8StringEncoding,
    });
}

/// Borrowed UTF-8 view of an NSString; valid until the string is released.
pub fn utf8(ns: Id) [:0]const u8 {
    const ptr = msgSend(?[*:0]const u8, ns, "UTF8String", .{}) orelse return "";
    return std.mem.span(ptr);
}

// ---------------------------------------------------------------------------
// Class construction
// ---------------------------------------------------------------------------

pub const ClassBuilder = struct {
    cls: Class,

    pub fn init(comptime name: [:0]const u8, comptime superclass: [:0]const u8) ClassBuilder {
        const cls = objc_allocateClassPair(getClass(superclass), name.ptr, 0);
        if (cls == null) {
            // Already registered (hot reload / duplicate init) - reuse it.
            return .{ .cls = objc_getClass(name.ptr) };
        }
        return .{ .cls = cls };
    }

    pub fn addIvar(self: ClassBuilder, comptime name: [:0]const u8, comptime T: type) void {
        _ = class_addIvar(
            self.cls,
            name.ptr,
            @sizeOf(T),
            std.math.log2_int(u8, @alignOf(T)),
            "^v",
        );
    }

    pub fn addMethod(
        self: ClassBuilder,
        comptime name: [:0]const u8,
        comptime types: [:0]const u8,
        imp: anytype,
    ) void {
        _ = class_addMethod(self.cls, sel_registerName(name.ptr), @ptrCast(&imp), types.ptr);
    }

    pub fn addProtocol(self: ClassBuilder, comptime name: [:0]const u8) void {
        if (objc_getProtocol(name.ptr)) |p| _ = class_addProtocol(self.cls, p);
    }

    pub fn register(self: ClassBuilder) Class {
        objc_registerClassPair(self.cls);
        return self.cls;
    }
};

/// Stash a Zig pointer on an instance. The ivar must have been declared with
/// `ClassBuilder.addIvar`.
pub fn setIvar(obj: Id, comptime name: [:0]const u8, value: ?*anyopaque) void {
    _ = object_setInstanceVariable(obj, name.ptr, value);
}

pub fn getIvar(comptime T: type, obj: Id, comptime name: [:0]const u8) ?*T {
    var out: ?*anyopaque = null;
    _ = object_getInstanceVariable(obj, name.ptr, &out);
    return @ptrCast(@alignCast(out));
}

test "selector and class caches are keyed per name" {
    // Regression: a cache struct that does not capture its comptime parameter
    // collapses into one shared global, making every lookup return the first.
    try std.testing.expect(sel("alloc") != sel("init"));
    try std.testing.expect(sel("setActivationPolicy:") != sel("sharedApplication"));
    try std.testing.expect(getClass("NSObject") != getClass("NSString"));
    try std.testing.expect(getClass("NSString") != null);
}
