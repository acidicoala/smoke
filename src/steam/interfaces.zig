//! Steam interface bookkeeping: the interface-name → concrete-version map, the
//! version → {function → vtable ordinal} lookup (parsed from the embedded
//! `interface_lookup.json`), the `SteamClient\d{3}` scanner over a read-only section, and
//! vtable function resolution.

const std = @import("std");
const builtin = @import("builtin");
const pouch = @import("pouch");
const hook = pouch.hook;
const lib = pouch.lib;
const logger = pouch.logger;

const platform = @import("../platform.zig");

pub const steam_client = "SteamClient";

/// One virtual to redirect: `function` is its name in the lookup table (for the ordinal);
/// `key` is a unique registry name (interface-prefixed, e.g. "ISteamUser_UserHasLicenseForApp")
/// disambiguating functions of the same name across interfaces; `target` is our body.
pub const HookEntry = struct { function: []const u8, key: []const u8, target: *const anyopaque };

/// The virtuals to hook on one interface family, matched by `prefix` against the live
/// version string (e.g. "STEAMAPPS_INTERFACE_VERSION"); `fallback` supplies ordinals when
/// the exact version is absent from the lookup table.
pub const HookGroup = struct { prefix: []const u8, fallback: []const u8, entries: []const HookEntry };

/// The digit count that ends every interface version string that smoke hooks
/// (`SteamClient021`, `STEAMAPPS_INTERFACE_VERSION009`, `SteamUser023`, …).
const version_digits = 3;

/// Upper bound on an interface-version string, for a stack NUL-copy before a `CreateInterface`
/// / `GetISteamGenericInterface` call (longest lookup key is 42 chars).
pub const max_version_len = 64;

/// Minimal interface-name → version strings, chosen for maximum compatibility (the lowest
/// versions whose vtable layout covers the functions smoke calls directly).
const name_to_version = std.StaticStringMap([]const u8).initComptime(.{
    .{ "ISteamClient", "SteamClient007" },
    .{ "ISteamUtils", "SteamUtils002" },
});

/// The concrete version string smoke uses to create `name` (e.g. "ISteamClient" →
/// "SteamClient007"), or null if it is not one smoke creates directly.
pub fn interfaceVersion(name: []const u8) ?[]const u8 {
    return name_to_version.get(name);
}

/// Scan a read-only section (`steam_api`'s `.rdata` / `.rodata`) for distinct version
/// strings of the form `<prefix>\d{3}`, writing each (borrowing `haystack`, first-seen
/// order, deduplicated) into `out` and returning the count (capped at `out.len`). A
/// hand-rolled matcher — no std regex.
pub fn findVersions(haystack: []const u8, prefix: []const u8, out: [][]const u8) usize {
    return collectVersions(haystack, prefix, out, 0);
}

/// `findVersions` continuing after `start` entries already in `out`, so several regions can
/// feed one deduplicated list.
fn collectVersions(haystack: []const u8, prefix: []const u8, out: [][]const u8, start: usize) usize {
    const len = prefix.len + version_digits;
    if (start >= out.len or haystack.len < len) return start;
    var count: usize = start;
    var i: usize = 0;
    outer: while (i + len <= haystack.len) : (i += 1) {
        if (!std.mem.eql(u8, haystack[i..][0..prefix.len], prefix)) continue;
        for (haystack[i + prefix.len ..][0..version_digits]) |c| {
            if (!std.ascii.isDigit(c)) continue :outer;
        }
        const match = haystack[i..][0..len];
        for (out[0..count]) |seen| {
            if (std.mem.eql(u8, seen, match)) {
                i += len - 1; // skip past a duplicate match
                continue :outer;
            }
        }
        out[count] = match;
        count += 1;
        if (count == out.len) break;
        i += len - 1; // matches don't overlap
    }
    return count;
}

/// The vtable ordinal of `function` within interface `version` (e.g.
/// "STEAMAPPS_INTERFACE_VERSION008" + "BIsDlcInstalled" → 7), or null if either is absent.
pub fn ordinal(version: []const u8, function: []const u8) ?u16 {
    const root = lookupRoot() orelse return null;
    const funcs = root.object.get(version) orelse return null;
    const value = funcs.object.get(function) orelse return null;
    return switch (value) {
        .integer => |n| std.math.cast(u16, n),
        else => null,
    };
}

/// Read the vtable pointer out of an object whose first word is it (Itanium / MSVC C++ ABIs).
fn vtableOf(ptr: *const anyopaque) [*]const *const anyopaque {
    return @as(*const [*]const *const anyopaque, @ptrCast(@alignCast(ptr))).*;
}

/// Resolve the address of `interface`::`function` on the live `instance` (its first word is
/// the vtable pointer), via the interface's minimal version and the ordinal lookup.
pub fn findFunction(instance: ?*const anyopaque, interface: []const u8, function: []const u8) ?*anyopaque {
    const inst = instance orelse return null;
    const version = interfaceVersion(interface) orelse return null;
    const ord = ordinal(version, function) orelse return null;
    return @constCast(vtableOf(inst)[ord]);
}

/// Scan a loaded module's read-only data for distinct `<prefix>\d{3}` versions, writing
/// them (first-seen, deduplicated) into `out` and returning the count. `base` is the module
/// image base (`steam_api`'s, where the version strings live).
pub fn scanModuleForVersions(base: ?*anyopaque, prefix: []const u8, out: [][]const u8) usize {
    const handle = base orelse return 0;
    const image_base = @intFromPtr(handle);
    const image: [*]const u8 = @ptrFromInt(image_base);
    if (builtin.target.os.tag == .linux) return scanSegments(image, prefix, out);

    var sections: [4]lib.Section = undefined;
    // The PE/ELF headers and section table sit in the first mapped page(s).
    const n = lib.getSections(image[0..0x2000], platform.read_only_section, &sections);
    if (n == 0) return 0;

    const sec = sections[0];
    const bytes = image[@intCast(sec.addr)..@intCast(sec.addr + sec.size)];
    return findVersions(bytes, prefix, out);
}

/// The ELF path. The loader does not map the section table, which sits at the end of the
/// file, so a section lookup finds nothing. The program headers sit at the start of the
/// first segment and are always mapped. The version strings are read-only data, which a
/// readable, non-writable `PT_LOAD` segment covers — in older libraries, the code segment
/// itself, because they merge `.rodata` into it.
fn scanSegments(image: [*]const u8, prefix: []const u8, out: [][]const u8) usize {
    const Elf = std.elf.ElfN;
    if (!std.mem.eql(u8, image[0..std.elf.MAGIC.len], std.elf.MAGIC)) return 0;
    const ehdr: *align(1) const Elf.Ehdr = @ptrCast(image);
    const phdrs = @as([*]align(1) const Elf.Phdr, @ptrCast(image + ehdr.phoff))[0..ehdr.phnum];

    // `image` is the lowest segment's address, so each segment sits at its distance from it.
    var min_vaddr: u64 = std.math.maxInt(u64);
    for (phdrs) |ph| {
        if (ph.type == .LOAD) min_vaddr = @min(min_vaddr, ph.vaddr);
    }

    var count: usize = 0;
    for (phdrs) |ph| {
        if (ph.type != .LOAD) continue;
        if (!ph.flags.R or ph.flags.W) continue;
        const offset: usize = @intCast(ph.vaddr - min_vaddr);
        count = collectVersions(image[offset..][0..@intCast(ph.filesz)], prefix, out, count);
        if (count == out.len) break;
    }
    return count;
}

/// The hook group whose `prefix` the live `version` string starts with, or null.
pub fn matchGroup(groups: []const HookGroup, version: []const u8) ?HookGroup {
    for (groups) |g| {
        if (std.mem.startsWith(u8, version, g.prefix)) return g;
    }
    return null;
}

/// Call `func(context, version)` for every interface-version key in the embedded lookup table.
/// The late-injection path uses this to re-request each known interface from a hooked
/// ISteamClient. Keys borrow the process-lifetime lookup arena.
pub fn forEachLookupVersion(context: anytype, comptime func: fn (@TypeOf(context), []const u8) void) void {
    const root = lookupRoot() orelse return;
    var it = root.object.iterator();
    while (it.next()) |kv| func(context, kv.key_ptr.*);
}

// Installed vtable swaps, keyed by function name and by the vtable they patched, so that a
// hook body can recover the original of its own `this` to call through. Versions of one
// interface can have different originals: under Proton each version has its own wrapper.
// Interception runs single-threaded during interface creation, so a bounded array without a
// lock suffices. Sized for the late-injection sweep, which hooks one instance per known
// interface version.
const max_swaps = 256;
var swaps: [max_swaps]SwapRecord = undefined;
var swaps_count: usize = 0;
const SwapRecord = struct { key: []const u8, vtable: usize, swap: hook.VTableEntrySwap };

/// Redirect the target virtuals of the live interface at `interface_ptr` (version
/// `version`) to our hook bodies, recording each original for later call-through. A slot that
/// already holds our hook is left alone. A pointer seen before is checked again, because
/// Proton's `lsteamclient` returns the same wrapper from each `CreateInterface` and rewrites
/// its vtable every time.
pub fn hookInterface(groups: []const HookGroup, interface_ptr: ?*anyopaque, version: []const u8) void {
    const ptr = interface_ptr orelse return;

    const group = matchGroup(groups, version) orelse return;
    // Resolve ordinals from the live version's own table, or — only when that exact version is
    // absent from the lookup — the fallback table. Never mix one version's ordinal into a
    // different version's vtable: a function missing from `lookup_version` is simply skipped
    // (its slot in this layout belongs to another function), matching the C++ `find_lookup`.
    const lookup_version = if (hasLookupVersion(version)) version else group.fallback;
    const vtable: [*]const *const anyopaque = @as(*const [*]const *const anyopaque, @ptrCast(@alignCast(ptr))).*;
    for (group.entries) |entry| {
        const ord = ordinal(lookup_version, entry.function) orelse continue;
        if (vtable[ord] == entry.target) continue; // this slot is already ours (shared/re-seen vtable)
        const swap = hook.VTableEntrySwap.init(ptr, ord, entry.target) catch |e| {
            logger.err("vtable swap failed for {s}[{d}]: {t}", .{ .src = @src(), .args = .{ entry.key, ord, e } });
            continue;
        };
        if (swaps_count < max_swaps) {
            swaps[swaps_count] = .{ .key = entry.key, .vtable = @intFromPtr(vtable), .swap = swap };
            swaps_count += 1;
        }
        logger.info("hooked {s} @ ordinal {d}", .{ .src = @src(), .args = .{ entry.key, ord } });
    }
}

/// The original (pre-swap) pointer for the hooked virtual registered under `key` in the
/// vtable of `this`, for a hook body to call through, or null if it was never hooked. With no
/// record for that vtable, or no `this`, the first record under `key` answers.
pub fn swappedOriginal(key: []const u8, this: ?*anyopaque) ?*const anyopaque {
    var first: ?*const anyopaque = null;
    for (swaps[0..swaps_count]) |rec| {
        if (!std.mem.eql(u8, rec.key, key)) continue;
        if (this) |object| {
            if (rec.vtable == @intFromPtr(@as(*const [*]const *const anyopaque, @ptrCast(@alignCast(object))).*)) return rec.swap.original_fn;
        }
        if (first == null) first = rec.swap.original_fn;
    }
    return first;
}

/// Restore every installed swap. Call during shutdown.
pub fn unhookAll() void {
    for (swaps[0..swaps_count]) |*rec| rec.swap.deinit();
    swaps_count = 0;
}

// The lookup JSON is large (~190KB) and only needed once interception begins, so it is
// parsed lazily into a dedicated process-lifetime arena (never freed — proxy lifetime).
var lookup_arena: std.heap.ArenaAllocator = undefined;
var lookup_root: ?std.json.Value = null;
var lookup_tried = false;

/// Whether the lookup table has an exact entry for `version` (vs. needing a fallback table).
fn hasLookupVersion(version: []const u8) bool {
    const root = lookupRoot() orelse return false;
    return root.object.contains(version);
}

fn lookupRoot() ?std.json.Value {
    if (lookup_root) |r| return r;
    if (lookup_tried) return null;
    lookup_tried = true;
    lookup_arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    lookup_root = std.json.parseFromSliceLeaky(
        std.json.Value,
        lookup_arena.allocator(),
        @embedFile("interface_lookup"),
        .{},
    ) catch null;
    return lookup_root;
}

// ─── tests ──────────────────────────────────────────────────────────────────

/// Allocate a 16-entry fake vtable with `fn_ptr` installed at `slot` (other slots undefined).
/// The caller frees it with `std.testing.allocator`.
fn fakeVtable(slot: u16, fn_ptr: *const anyopaque) ![]*const anyopaque {
    const v = try std.testing.allocator.alloc(*const anyopaque, 16);
    v[slot] = fn_ptr;
    return v;
}

test "findVersions: distinct, deduplicated, first-seen order" {
    const data = "junkSteamClient020moreSteamClient017xxSteamClient020end";
    var out: [8][]const u8 = undefined;
    const n = findVersions(data, steam_client, &out);
    try std.testing.expectEqual(@as(usize, 2), n);
    try std.testing.expectEqualStrings("SteamClient020", out[0]);
    try std.testing.expectEqualStrings("SteamClient017", out[1]);
}

test "findVersions: requires exactly three digits and the full prefix" {
    var out: [4][]const u8 = undefined;
    try std.testing.expectEqual(@as(usize, 0), findVersions("SteamClient", steam_client, &out));
    try std.testing.expectEqual(@as(usize, 0), findVersions("SteamClientXY7", steam_client, &out));
    try std.testing.expectEqual(@as(usize, 0), findVersions("SteamClient12", steam_client, &out));
    // Four trailing digits still match the first three.
    try std.testing.expectEqual(@as(usize, 1), findVersions("SteamClient0210", steam_client, &out));
    try std.testing.expectEqualStrings("SteamClient021", out[0]);
}

test "findVersions: caps at out.len" {
    var one: [1][]const u8 = undefined;
    try std.testing.expectEqual(@as(usize, 1), findVersions("SteamClient001SteamClient002", steam_client, &one));
}

test "findVersions: finds the versions of any interface family by its prefix" {
    // A newer SDK names a version that the lookup table does not hold.
    const data = "SteamAPI_SteamApps_v009\x00STEAMAPPS_INTERFACE_VERSION009\x00SteamUser023\x00";
    var out: [4][]const u8 = undefined;
    try std.testing.expectEqual(@as(usize, 1), findVersions(data, "STEAMAPPS_INTERFACE_VERSION", &out));
    try std.testing.expectEqualStrings("STEAMAPPS_INTERFACE_VERSION009", out[0]);
    try std.testing.expectEqual(@as(usize, 1), findVersions(data, "SteamUser", &out));
    try std.testing.expectEqualStrings("SteamUser023", out[0]);
}

test "interfaceVersion maps the directly-created interfaces" {
    try std.testing.expectEqualStrings("SteamClient007", interfaceVersion("ISteamClient").?);
    try std.testing.expectEqualStrings("SteamUtils002", interfaceVersion("ISteamUtils").?);
    try std.testing.expectEqual(@as(?[]const u8, null), interfaceVersion("ISteamApps"));
}

test "ordinal: parity with interface_lookup.json for known entries" {
    try std.testing.expectEqual(@as(?u16, 6), ordinal("STEAMAPPS_INTERFACE_VERSION008", "BIsSubscribedApp"));
    try std.testing.expectEqual(@as(?u16, 7), ordinal("STEAMAPPS_INTERFACE_VERSION008", "BIsDlcInstalled"));
    try std.testing.expectEqual(@as(?u16, 10), ordinal("STEAMAPPS_INTERFACE_VERSION008", "GetDLCCount"));
    try std.testing.expectEqual(@as(?u16, 11), ordinal("STEAMAPPS_INTERFACE_VERSION008", "BGetDLCDataByIndex"));
    try std.testing.expectEqual(@as(?u16, null), ordinal("STEAMAPPS_INTERFACE_VERSION008", "NoSuchFunction"));
    try std.testing.expectEqual(@as(?u16, null), ordinal("NoSuchVersion999", "BIsDlcInstalled"));
}

test "hookInterface swaps the mapped vtable slot and records the original; dedups by pointer" {
    unhookAll();

    const S = struct {
        fn orig() callconv(.c) u32 {
            return 1;
        }
        fn hook() callconv(.c) u32 {
            return 2;
        }
    };
    const Fn = *const fn () callconv(.c) u32;

    // GetDLCCount is ordinal 10 in STEAMAPPS_INTERFACE_VERSION008.
    const ord = ordinal("STEAMAPPS_INTERFACE_VERSION008", "GetDLCCount").?;
    const vtable = try fakeVtable(ord, @ptrCast(&S.orig));
    defer std.testing.allocator.free(vtable);
    // Undo the hooks before the vtables they wrote to are freed (defers run in reverse).
    defer unhookAll();
    var object_vptr: [*]const *const anyopaque = vtable.ptr;
    const instance: *anyopaque = @ptrCast(&object_vptr);

    const groups = [_]HookGroup{.{
        .prefix = "STEAMAPPS_INTERFACE_VERSION",
        .fallback = "STEAMAPPS_INTERFACE_VERSION008",
        .entries = &.{.{ .function = "GetDLCCount", .key = "ISteamApps_GetDLCCount", .target = @ptrCast(&S.hook) }},
    }};

    hookInterface(&groups, instance, "STEAMAPPS_INTERFACE_VERSION008");

    // The slot now calls our hook; the recorded original still reaches the real body.
    try std.testing.expectEqual(@as(u32, 2), @as(Fn, @ptrCast(vtable[ord]))());
    const original = swappedOriginal("ISteamApps_GetDLCCount", null) orelse return error.TestExpectedOriginal;
    try std.testing.expectEqual(@as(u32, 1), @as(Fn, @ptrCast(original))());

    // Re-hooking the same pointer is a no-op (no duplicate swap record).
    const before = swaps_count;
    hookInterface(&groups, instance, "STEAMAPPS_INTERFACE_VERSION008");
    try std.testing.expectEqual(before, swaps_count);

    // The owner rewrites the slot, as Proton's lsteamclient does on each CreateInterface. The
    // next sighting of the same pointer hooks it again, and the original stays the real body.
    vtable[ord] = @ptrCast(&S.orig);
    hookInterface(&groups, instance, "STEAMAPPS_INTERFACE_VERSION008");
    try std.testing.expectEqual(@as(u32, 2), @as(Fn, @ptrCast(vtable[ord]))());
    try std.testing.expectEqual(before + 1, swaps_count);
    try std.testing.expectEqual(@as(u32, 1), @as(Fn, @ptrCast(swappedOriginal("ISteamApps_GetDLCCount", null).?))());
}

test "hookInterface skips a function absent from a present version (no wrong-slot swap)" {
    unhookAll();

    const S = struct {
        fn slot() callconv(.c) void {}
        fn hook() callconv(.c) void {}
    };

    // STEAMAPPS_INTERFACE_VERSION002 is in the lookup but predates GetDLCCount (ordinal 10 in
    // v008's layout); it does carry BIsSubscribedApp. The buggy per-function fallback would
    // borrow v008's ordinal-10 and clobber an unrelated slot in v002's vtable.
    const sub_ord = ordinal("STEAMAPPS_INTERFACE_VERSION002", "BIsSubscribedApp").?;
    try std.testing.expectEqual(@as(?u16, null), ordinal("STEAMAPPS_INTERFACE_VERSION002", "GetDLCCount"));
    const count_ord = ordinal("STEAMAPPS_INTERFACE_VERSION008", "GetDLCCount").?;

    const vtable = try std.testing.allocator.alloc(*const anyopaque, 32);
    defer std.testing.allocator.free(vtable);
    // Undo the hooks before the vtables they wrote to are freed (defers run in reverse).
    defer unhookAll();
    for (vtable) |*e| e.* = @ptrCast(&S.slot);
    var object_vptr: [*]const *const anyopaque = vtable.ptr;
    const instance: *anyopaque = @ptrCast(&object_vptr);

    const groups = [_]HookGroup{.{
        .prefix = "STEAMAPPS_INTERFACE_VERSION",
        .fallback = "STEAMAPPS_INTERFACE_VERSION008",
        .entries = &.{
            .{ .function = "BIsSubscribedApp", .key = "ISteamApps_BIsSubscribedApp", .target = @ptrCast(&S.hook) },
            .{ .function = "GetDLCCount", .key = "ISteamApps_GetDLCCount", .target = @ptrCast(&S.hook) },
        },
    }};

    hookInterface(&groups, instance, "STEAMAPPS_INTERFACE_VERSION002");

    // The present function is hooked; the absent one leaves v008's ordinal-10 slot untouched.
    try std.testing.expectEqual(@as(*const anyopaque, @ptrCast(&S.hook)), vtable[sub_ord]);
    try std.testing.expectEqual(@as(*const anyopaque, @ptrCast(&S.slot)), vtable[count_ord]);
    try std.testing.expectEqual(@as(?*const anyopaque, null), swappedOriginal("ISteamApps_GetDLCCount", null));
}

test "hookInterface hooks a second distinct vtable for the same key (late injection)" {
    unhookAll();

    const S = struct {
        fn orig() callconv(.c) void {}
        fn hook() callconv(.c) void {}
    };
    const ord = ordinal("STEAMAPPS_INTERFACE_VERSION008", "GetDLCCount").?;

    const vt1 = try fakeVtable(ord, @ptrCast(&S.orig));
    defer std.testing.allocator.free(vt1);
    const vt2 = try fakeVtable(ord, @ptrCast(&S.orig));
    defer std.testing.allocator.free(vt2);
    // Undo the hooks before the vtables they wrote to are freed (defers run in reverse).
    defer unhookAll();
    var vp1: [*]const *const anyopaque = vt1.ptr;
    var vp2: [*]const *const anyopaque = vt2.ptr;

    const groups = [_]HookGroup{.{
        .prefix = "STEAMAPPS_INTERFACE_VERSION",
        .fallback = "STEAMAPPS_INTERFACE_VERSION008",
        .entries = &.{.{ .function = "GetDLCCount", .key = "ISteamApps_GetDLCCount", .target = @ptrCast(&S.hook) }},
    }};

    hookInterface(&groups, @ptrCast(&vp1), "STEAMAPPS_INTERFACE_VERSION008");
    hookInterface(&groups, @ptrCast(&vp2), "STEAMAPPS_INTERFACE_VERSION008");

    // Both instances' slots are redirected — a name-keyed guard would have skipped the second.
    try std.testing.expectEqual(@as(*const anyopaque, @ptrCast(&S.hook)), vt1[ord]);
    try std.testing.expectEqual(@as(*const anyopaque, @ptrCast(&S.hook)), vt2[ord]);
    try std.testing.expectEqual(@as(usize, 2), swaps_count);
}

test "swappedOriginal answers with the original of the caller's own vtable" {
    unhookAll();

    const S = struct {
        fn orig1() callconv(.c) u32 {
            return 1;
        }
        fn orig2() callconv(.c) u32 {
            return 2;
        }
        fn hook() callconv(.c) u32 {
            return 0;
        }
    };
    const ord = ordinal("STEAMAPPS_INTERFACE_VERSION008", "GetDLCCount").?;

    // Two versions of one interface, each with its own original, as Proton's wrappers are.
    const vt1 = try fakeVtable(ord, @ptrCast(&S.orig1));
    defer std.testing.allocator.free(vt1);
    const vt2 = try fakeVtable(ord, @ptrCast(&S.orig2));
    defer std.testing.allocator.free(vt2);
    defer unhookAll();
    var vp1: [*]const *const anyopaque = vt1.ptr;
    var vp2: [*]const *const anyopaque = vt2.ptr;
    var unknown: [*]const *const anyopaque = vt2.ptr + 1;

    const groups = [_]HookGroup{.{
        .prefix = "STEAMAPPS_INTERFACE_VERSION",
        .fallback = "STEAMAPPS_INTERFACE_VERSION008",
        .entries = &.{.{ .function = "GetDLCCount", .key = "ISteamApps_GetDLCCount", .target = @ptrCast(&S.hook) }},
    }};
    hookInterface(&groups, @ptrCast(&vp1), "STEAMAPPS_INTERFACE_VERSION008");
    hookInterface(&groups, @ptrCast(&vp2), "STEAMAPPS_INTERFACE_VERSION008");

    const Fn = *const fn () callconv(.c) u32;
    try std.testing.expectEqual(@as(u32, 1), @as(Fn, @ptrCast(swappedOriginal("ISteamApps_GetDLCCount", @ptrCast(&vp1)).?))());
    try std.testing.expectEqual(@as(u32, 2), @as(Fn, @ptrCast(swappedOriginal("ISteamApps_GetDLCCount", @ptrCast(&vp2)).?))());
    // A vtable with no record falls back to the first one.
    try std.testing.expectEqual(@as(u32, 1), @as(Fn, @ptrCast(swappedOriginal("ISteamApps_GetDLCCount", @ptrCast(&unknown)).?))());
}

test "hookInterface does not re-swap a shared vtable slot (no recursion corruption)" {
    unhookAll();

    const S = struct {
        fn orig() callconv(.c) u32 {
            return 1;
        }
        fn hook() callconv(.c) u32 {
            return 2;
        }
    };
    const Fn = *const fn () callconv(.c) u32;
    const ord = ordinal("STEAMAPPS_INTERFACE_VERSION008", "GetDLCCount").?;

    const vtable = try fakeVtable(ord, @ptrCast(&S.orig));
    defer std.testing.allocator.free(vtable);
    // Undo the hooks before the vtables they wrote to are freed (defers run in reverse).
    defer unhookAll();
    // Two distinct object pointers sharing one vtable (the singleton-interface case).
    var vp_a: [*]const *const anyopaque = vtable.ptr;
    var vp_b: [*]const *const anyopaque = vtable.ptr;

    const groups = [_]HookGroup{.{
        .prefix = "STEAMAPPS_INTERFACE_VERSION",
        .fallback = "STEAMAPPS_INTERFACE_VERSION008",
        .entries = &.{.{ .function = "GetDLCCount", .key = "ISteamApps_GetDLCCount", .target = @ptrCast(&S.hook) }},
    }};

    hookInterface(&groups, @ptrCast(&vp_a), "STEAMAPPS_INTERFACE_VERSION008");
    hookInterface(&groups, @ptrCast(&vp_b), "STEAMAPPS_INTERFACE_VERSION008");

    // The slot is swapped exactly once; the recorded original is still the real body (a second
    // swap would have captured our own hook, recursing forever on call-through).
    try std.testing.expectEqual(@as(usize, 1), swaps_count);
    const original = swappedOriginal("ISteamApps_GetDLCCount", null) orelse return error.TestExpectedOriginal;
    try std.testing.expectEqual(@as(u32, 1), @as(Fn, @ptrCast(original))());
}

test "forEachLookupVersion visits the embedded interface versions" {
    const Counter = struct {
        var total: usize = 0;
        var saw_apps_008 = false;
        fn visit(_: void, version: []const u8) void {
            total += 1;
            if (std.mem.eql(u8, version, "STEAMAPPS_INTERFACE_VERSION008")) saw_apps_008 = true;
        }
    };
    Counter.total = 0;
    Counter.saw_apps_008 = false;
    forEachLookupVersion({}, Counter.visit);
    try std.testing.expect(Counter.total > 0);
    try std.testing.expect(Counter.saw_apps_008);
}

test "findFunction indexes a fake vtable via the ordinal lookup" {
    const S = struct {
        fn slot() callconv(.c) void {}
    };
    // ISteamUtils → SteamUtils002, where GetAppID is ordinal 9 in the lookup table.
    const want = ordinal("SteamUtils002", "GetAppID") orelse return error.TestExpectedOrdinal;
    var vtable: [32]*const anyopaque = undefined;
    vtable[want] = @ptrCast(&S.slot);
    var object_vptr: [*]const *const anyopaque = &vtable;
    const instance: *const anyopaque = @ptrCast(&object_vptr);
    try std.testing.expectEqual(@as(?*anyopaque, @constCast(vtable[want])), findFunction(instance, "ISteamUtils", "GetAppID"));
}

test "scanSegments reads read-only segments and skips writable ones" {
    const Elf = std.elf.ElfN;
    var buf: [512]u8 align(@alignOf(Elf.Ehdr)) = @splat(0);
    @memcpy(buf[0..std.elf.MAGIC.len], std.elf.MAGIC);
    const ehdr: *align(1) Elf.Ehdr = @ptrCast(&buf);
    ehdr.phoff = @sizeOf(Elf.Ehdr);
    ehdr.phnum = 2;

    const ro = "SteamClient017\x00SteamClient020\x00";
    const rw = "SteamClient099\x00";
    @memcpy(buf[256..][0..ro.len], ro);
    @memcpy(buf[384..][0..rw.len], rw);

    const phdrs: [*]align(1) Elf.Phdr = @ptrCast(&buf[@sizeOf(Elf.Ehdr)]);
    // A code segment with merged read-only data, then a writable data segment.
    phdrs[0] = .{ .type = .LOAD, .flags = .{ .R = true, .X = true }, .offset = 0, .vaddr = 0, .paddr = 0, .filesz = 384, .memsz = 384, .@"align" = 0 };
    phdrs[1] = .{ .type = .LOAD, .flags = .{ .R = true, .W = true }, .offset = 384, .vaddr = 384, .paddr = 384, .filesz = 128, .memsz = 128, .@"align" = 0 };

    var out: [8][]const u8 = undefined;
    const n = scanSegments(&buf, steam_client, &out);
    try std.testing.expectEqual(@as(usize, 2), n);
    try std.testing.expectEqualStrings("SteamClient017", out[0]);
    try std.testing.expectEqualStrings("SteamClient020", out[1]);
}

test "scanSegments rejects an image without the ELF magic" {
    var buf: [128]u8 align(@alignOf(std.elf.ElfN.Ehdr)) = @splat(0);
    var out: [4][]const u8 = undefined;
    try std.testing.expectEqual(@as(usize, 0), scanSegments(&buf, steam_client, &out));
}
