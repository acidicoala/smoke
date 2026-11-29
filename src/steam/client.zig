//! steamclient interception: watch for the steamclient module to load, then detour its
//! exported `CreateInterface` so every interface the game requests passes through us. The
//! detour calls the original, then hooks the returned interface's vtable.

const std = @import("std");
const pouch = @import("pouch");
const hook = pouch.hook;
const lib = pouch.lib;
const lib_events = pouch.lib_events;
const logger = pouch.logger;

const abi = @import("abi.zig");
const interfaces = @import("interfaces.zig");
const original = @import("../original.zig");
const platform = @import("../platform.zig");
const smoke = @import("../smoke.zig");
const types = @import("smoke").types;
const virtuals = @import("virtuals.zig");

const cc = abi.call_conv;

/// steamclient's exported entry point: `void* CreateInterface(const char* version, int* code)`.
/// A flat C export — cdecl on x86, the standard convention on x64 — so `callconv(.c)` fits.
const CreateInterfaceFn = *const fn (version: ?[*:0]const u8, return_code: ?*c_int) callconv(.c) ?*anyopaque;

// ISteamClient / ISteamUtils virtuals used to resolve the AppID, declared with the member
// calling convention (`this` first) so the vtable slots are invoked with the right ABI.
const GetISteamUtilsFn = fn (this: *anyopaque, pipe: types.HSteamPipe, version: [*:0]const u8) callconv(cc) ?*anyopaque;
const GetAppIdFn = fn (this: *anyopaque) callconv(cc) types.AppId;

var listener: ?*lib_events.Listener = null;
var detour: ?hook.Detour = null;
var post_init_done: std.atomic.Value(bool) = .{ .raw = false };

/// Register a one-shot listener that fires when steamclient maps. Safe to call in either
/// mode; if steamclient is already mapped, the OS arm dispatches against it immediately.
pub fn armListener(gpa: std.mem.Allocator) lib_events.Error!void {
    // Under Proton the detour goes on lsteamclient, which loads before the native steamclient
    // and receives its calls. A process has only one detour, on the module seen first.
    const entries: []const lib_events.Entry = if (platform.is_windows) &.{
        .{ .name = platform.proton_steamclient_module, .callback = onSteamclientLoaded },
        .{ .name = platform.steamclient_module, .callback = onSteamclientLoaded },
    } else &.{
        .{ .name = platform.steamclient_module, .callback = onSteamclientLoaded },
    };
    listener = try lib_events.Listener.init(gpa, entries);
}

pub fn disarmListener() void {
    if (listener) |l| {
        l.deinit();
        listener = null;
    }
    if (detour) |*d| {
        d.deinit();
        detour = null;
    }
}

/// Fired when steamclient loads: detour its `CreateInterface`. Returns true (one-shot).
fn onSteamclientLoaded(module: ?*anyopaque, context: ?*anyopaque) bool {
    _ = context;
    const handle = module orelse return true;
    // Install once. A second `Detour.init` would patch an already-patched `CreateInterface`,
    // so the new detour's trampoline would hold the first one's jump and calling through it
    // would re-enter the hook instead of reaching steamclient.
    if (detour != null) return true;
    logger.info("steamclient loaded @ 0x{x}", .{ .src = @src(), .args = .{@intFromPtr(handle)} });

    const target = lib.getExport(handle, "CreateInterface") orelse {
        logger.warn("steamclient: CreateInterface export not found", .{ .src = @src() });
        return true;
    };
    detour = hook.Detour.init(target, @ptrCast(&createInterfaceHook)) catch |e| {
        logger.err("steamclient: failed to detour CreateInterface: {t}", .{ .src = @src(), .args = .{e} });
        return true;
    };
    logger.info("steamclient: CreateInterface detoured", .{ .src = @src() });

    if (original.isHookMode()) lateInjectFallback();
    return true;
}

/// Hook-mode fallback: SteamAPI may already be initialized, so the game won't create new
/// interfaces for us to intercept. For each steamclient version baked into the original
/// `steam_api` image, re-create an ISteamClient through the captured original `CreateInterface`,
/// hook its accessor vtable, then drive `GetISteamGenericInterface` for every known interface
/// version so the now-hooked accessor re-hooks the game's existing instances.
fn lateInjectFallback() void {
    var versions: [8][]const u8 = undefined;
    const n = interfaces.scanModuleForVersions(original.baseHandle(), interfaces.steam_client, &versions);
    if (n == 0) {
        logger.warn("late injection: no steamclient versions found in the steam_api image", .{ .src = @src() });
        return;
    }
    const create_interface = (detour orelse return).original(CreateInterfaceFn);

    for (versions[0..n]) |v| {
        logger.info("late injection: re-creating '{s}'", .{ .src = @src(), .args = .{v} });
        var buf: [interfaces.max_version_len:0]u8 = undefined;
        const version_z = std.mem.printSentinel(&buf, "{s}", .{v}, 0) catch continue;

        const client = create_interface(version_z, null) orelse continue;
        interfaces.hookInterface(virtuals.hook_groups, client, v);
        virtuals.rehookExistingInterfaces(client);
        rehookImageVersions(client);
    }
}

/// Request each hooked interface version that the `steam_api` image names, through the
/// hooked `client`. The game's SDK can be newer than the lookup table, so the table alone can
/// miss the version that the game holds, such as `STEAMAPPS_INTERFACE_VERSION009`.
fn rehookImageVersions(client: *anyopaque) void {
    for (virtuals.hook_groups) |group| {
        if (std.mem.eql(u8, group.prefix, interfaces.steam_client)) continue;
        var found: [8][]const u8 = undefined;
        const n = interfaces.scanModuleForVersions(original.baseHandle(), group.prefix, &found);
        for (found[0..n]) |v| virtuals.requestExistingInterface(client, v);
    }
}

/// Our `CreateInterface` replacement: run deferred init once, call the original, then hook
/// the returned interface's vtable so subsequent virtual calls route through us.
fn createInterfaceHook(version: ?[*:0]const u8, return_code: ?*c_int) callconv(.c) ?*anyopaque {
    if (!post_init_done.swap(true, .seq_cst)) smoke.postInit();

    const orig_fn = (detour orelse return null).original(CreateInterfaceFn);
    const result = orig_fn(version, return_code);

    if (version) |v| {
        logger.debug("CreateInterface('{s}') -> 0x{x}", .{
            .src = @src(),
            .args = .{ std.mem.span(v), @intFromPtr(result orelse return result) },
        });
        interfaces.hookInterface(virtuals.hook_groups, result, std.mem.span(v));
    }
    return result;
}

/// Resolve the AppID via the live steamclient: create an ISteamClient, ask it for the
/// ISteamUtils of the game's pipe, then call GetAppID. Returns null, with a warning, if
/// steamclient was never detoured, any interface or slot is missing, or the call yields 0.
pub fn appIdFromSteamClient() ?types.AppId {
    const create_interface = (detour orelse return null).original(CreateInterfaceFn);
    const client = create_interface("SteamClient007", null) orelse
        return lookupFailed("CreateInterface('SteamClient007') returned null");
    const get_utils = virtualFn(GetISteamUtilsFn, client, "ISteamClient", "GetISteamUtils") orelse
        return lookupFailed("no ISteamClient::GetISteamUtils slot");

    // Pipe 1 is the default handle: the pipe that the game's own SteamAPI_Init opened, which
    // belongs to the game's app. A new pipe from CreateSteamPipe belongs to no app, and its
    // GetAppID returns 0.
    const utils = get_utils(client, 1, "SteamUtils002") orelse
        return lookupFailed("GetISteamUtils(pipe 1, 'SteamUtils002') returned null");
    const get_app_id = virtualFn(GetAppIdFn, utils, "ISteamUtils", "GetAppID") orelse
        return lookupFailed("no ISteamUtils::GetAppID slot");

    const app_id = get_app_id(utils);
    if (app_id == 0) return lookupFailed("ISteamUtils::GetAppID returned 0");
    return app_id;
}

fn lookupFailed(comptime reason: []const u8) ?types.AppId {
    logger.warn("app id through steamclient: " ++ reason, .{ .src = @src() });
    return null;
}

/// Resolve a vtable slot on `instance` by interface+function name, typed as `*const Fn`, or
/// null if the slot can't be found.
fn virtualFn(Fn: type, instance: *anyopaque, interface: []const u8, function: []const u8) ?*const Fn {
    return @ptrCast(interfaces.findFunction(instance, interface, function) orelse return null);
}
