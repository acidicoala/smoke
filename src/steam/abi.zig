//! The ABI shim for hooked Steamworks virtuals.
//!
//! A C++ virtual member takes `this` as a hidden first argument. The only target where its
//! placement differs from a normal first argument is **Win x86**, where `this` is passed in
//! ECX (`__thiscall`). Zig's `.x86_thiscall` convention places a leading `this` parameter in
//! ECX, so a body declared `fn(this, args...) callconv(call_conv)` matches the member ABI on
//! every target — no manual register/EDX shim like the C++ reference needs.

const std = @import("std");

const interfaces = @import("interfaces.zig");
const platform = @import("../platform.zig");

/// The calling convention of a hooked Steamworks virtual on this target.
pub const call_conv: std.lang.CallingConvention =
    if (platform.is_windows and platform.bitness == 32) .{ .x86_thiscall = .{} } else .c;

/// The swapped-out original of the virtual registered under `key` in the vtable of `this`,
/// typed as a pointer to `Fn` so a hook body can call through to it. A body only runs because
/// we installed it, which recorded the original — so the lookup is asserted present.
pub fn original(comptime key: []const u8, this: *anyopaque, Fn: type) *const Fn {
    return @ptrCast(@alignCast(interfaces.swappedOriginal(key, this).?));
}

// ─── tests ──────────────────────────────────────────────────────────────────

test "ABI shim round-trips this + args + return through the swap and original()" {
    interfaces.unhookAll();

    const T = struct {
        // A fake member proving `this` and both args marshal correctly.
        fn realFn(self: *anyopaque, a: u32, b: u32) callconv(call_conv) u64 {
            return @intFromPtr(self) +% a +% b;
        }
        // Our hook: delegate to the original, then mark that we ran (+1).
        fn hookFn(self: *anyopaque, a: u32, b: u32) callconv(call_conv) u64 {
            const orig = original("ISteamApps_GetDLCCount", self, @TypeOf(realFn));
            return orig(self, a, b) +% 1;
        }
    };
    const Fn = *const fn (self: *anyopaque, a: u32, b: u32) callconv(call_conv) u64;

    // GetDLCCount is ordinal 10 in STEAMAPPS_INTERFACE_VERSION008; the fake vtable's slot
    // type is ours, independent of the real GetDLCCount signature.
    const ord = interfaces.ordinal("STEAMAPPS_INTERFACE_VERSION008", "GetDLCCount").?;
    const vtable = try std.testing.allocator.alloc(*const anyopaque, 16);
    defer std.testing.allocator.free(vtable);
    // Undo the hooks before the vtables they wrote to are freed (defers run in reverse).
    defer interfaces.unhookAll();
    vtable[ord] = @ptrCast(&T.realFn);
    var object_vptr: [*]const *const anyopaque = vtable.ptr;
    const instance: *anyopaque = @ptrCast(&object_vptr);

    const groups = [_]interfaces.HookGroup{.{
        .prefix = "STEAMAPPS_INTERFACE_VERSION",
        .fallback = "STEAMAPPS_INTERFACE_VERSION008",
        .entries = &.{.{ .function = "GetDLCCount", .key = "ISteamApps_GetDLCCount", .target = @ptrCast(&T.hookFn) }},
    }};
    interfaces.hookInterface(&groups, instance, "STEAMAPPS_INTERFACE_VERSION008");

    const a: u32 = 7;
    const b: u32 = 35;
    const got = @as(Fn, @ptrCast(vtable[ord]))(instance, a, b);
    try std.testing.expectEqual(@intFromPtr(instance) +% a +% b +% 1, got);
}
