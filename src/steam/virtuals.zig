//! The per-interface hooked virtual function bodies — ISteamApps, ISteamClient, ISteamUser,
//! ISteamGameServer, ISteamInventory — and the `hook_groups` table binding each
//! interface family to the virtuals smoke replaces on it.
//!
//! Each body is declared with the member calling convention (`abi.call_conv`, `this` first)
//! and reaches the swapped-out original via `abi.original`. The bodies call the original,
//! then ask the core (the `smoke` module) for the unlock and injection decisions.

const std = @import("std");

const abi = @import("abi.zig");
const core = @import("smoke");
const interfaces = @import("interfaces.zig");
const smoke = @import("../smoke.zig");
const steam_apps = core.steam_apps;
const steam_inventory = core.steam_inventory;
const steam_user = core.steam_user;
const t = core.types;

const cc = abi.call_conv;

// ─── ISteamClient ─────────────────────────────────────────────────────────────
// Each accessor returns an interface the game will call; hook its vtable too, so virtuals
// obtained this way (not only via steamclient!CreateInterface) are intercepted.

const GetInterfaceFn = fn (this: *anyopaque, user: t.HSteamUser, pipe: t.HSteamPipe, version: [*:0]const u8) callconv(cc) ?*anyopaque;

fn getInterface(comptime key: []const u8, this: *anyopaque, user: t.HSteamUser, pipe: t.HSteamPipe, version: [*:0]const u8) ?*anyopaque {
    const result = abi.original(key, this, GetInterfaceFn)(this, user, pipe, version);
    if (result) |r| interfaces.hookInterface(hook_groups, r, std.mem.span(version));
    return result;
}

// zlinter-disable function_naming max_positional_args - a hook has the name and the parameters of the Steam method that it replaces
fn ISteamClient_GetISteamApps(this: *anyopaque, user: t.HSteamUser, pipe: t.HSteamPipe, version: [*:0]const u8) callconv(cc) ?*anyopaque {
    return getInterface("ISteamClient_GetISteamApps", this, user, pipe, version);
}
fn ISteamClient_GetISteamUser(this: *anyopaque, user: t.HSteamUser, pipe: t.HSteamPipe, version: [*:0]const u8) callconv(cc) ?*anyopaque {
    return getInterface("ISteamClient_GetISteamUser", this, user, pipe, version);
}
fn ISteamClient_GetISteamGenericInterface(this: *anyopaque, user: t.HSteamUser, pipe: t.HSteamPipe, version: [*:0]const u8) callconv(cc) ?*anyopaque {
    return getInterface("ISteamClient_GetISteamGenericInterface", this, user, pipe, version);
}
fn ISteamClient_GetISteamInventory(this: *anyopaque, user: t.HSteamUser, pipe: t.HSteamPipe, version: [*:0]const u8) callconv(cc) ?*anyopaque {
    return getInterface("ISteamClient_GetISteamInventory", this, user, pipe, version);
}

/// Late-injection re-hook. `client` is a freshly-created ISteamClient whose accessor vtable we
/// have already hooked; ask it (via the now-hooked GetISteamGenericInterface, with the game's
/// default user=1/pipe=1 handles) for every interface version smoke targets, so each call
/// routes through our accessor hook and re-hooks the game's *existing* instance.
pub fn rehookExistingInterfaces(client: *anyopaque) void {
    interfaces.forEachLookupVersion(client, requestExistingInterface);
}

/// Ask `client`'s hooked accessor for the game's existing instance of `version`, which the
/// accessor then hooks in place.
pub fn requestExistingInterface(client: *anyopaque, version: []const u8) void {
    // Only the families smoke hooks; ISteamClient's own accessors are already hooked on `client`.
    const group = interfaces.matchGroup(hook_groups, version) orelse return;
    if (std.mem.eql(u8, group.prefix, interfaces.steam_client)) return;

    var buf: [interfaces.max_version_len:0]u8 = undefined;
    const version_z = std.mem.printSentinel(&buf, "{s}", .{version}, 0) catch return;
    // user=1/pipe=1 are the handles the game uses by default, so SteamAPI returns the existing
    // instance rather than creating a fresh one.
    _ = ISteamClient_GetISteamGenericInterface(client, 1, 1, version_z);
}

// ─── ISteamApps ───────────────────────────────────────────────────────────────

fn ISteamApps_BIsSubscribedApp(this: *anyopaque, dlc_id: t.AppId) callconv(cc) bool {
    const orig = abi.original("ISteamApps_BIsSubscribedApp", this, @TypeOf(ISteamApps_BIsSubscribedApp))(this, dlc_id);
    return steam_apps.isDlcUnlocked("BIsSubscribedApp", smoke.getAppId(), dlc_id, orig);
}
fn ISteamApps_BIsDlcInstalled(this: *anyopaque, dlc_id: t.AppId) callconv(cc) bool {
    const orig = abi.original("ISteamApps_BIsDlcInstalled", this, @TypeOf(ISteamApps_BIsDlcInstalled))(this, dlc_id);
    return steam_apps.isDlcUnlocked("BIsDlcInstalled", smoke.getAppId(), dlc_id, orig);
}
fn ISteamApps_GetDLCCount(this: *anyopaque) callconv(cc) c_int {
    const orig = abi.original("ISteamApps_GetDLCCount", this, @TypeOf(ISteamApps_GetDLCCount))(this);
    return steam_apps.getDlcCount(smoke.getAppId(), orig, .{
        .context = this,
        .get_data = DlcData.getData,
        .is_subscribed = DlcData.isSubscribed,
    });
}
fn ISteamApps_BGetDLCDataByIndex(this: *anyopaque, dlc: c_int, p_dlc_id: [*c]t.AppId, p_available: [*c]bool, p_name: [*c]u8, name_buf_size: c_int) callconv(cc) bool {
    return steam_apps.getDlcDataByIndex(smoke.getAppId(), dlc, p_dlc_id, p_available, p_name, name_buf_size, .{
        .context = this,
        .get_data = DlcData.getData,
        .is_subscribed = DlcData.isSubscribed,
    });
}

/// Steam's originals, in the shape `steam_apps.getDlcCount` and `getDlcDataByIndex` call them.
const DlcData = struct {
    fn getData(this: *anyopaque, dlc: c_int, p_dlc_id: *t.AppId, p_available: *bool, p_name: [*c]u8, name_buf_size: c_int) bool {
        return abi.original("ISteamApps_BGetDLCDataByIndex", this, @TypeOf(ISteamApps_BGetDLCDataByIndex))(this, dlc, p_dlc_id, p_available, p_name, name_buf_size);
    }
    fn isSubscribed(this: *anyopaque, dlc_id: t.AppId) bool {
        return abi.original("ISteamApps_BIsSubscribedApp", this, @TypeOf(ISteamApps_BIsSubscribedApp))(this, dlc_id);
    }
};

// ─── ISteamUser / ISteamGameServer ────────────────────────────────────────────

fn ISteamUser_UserHasLicenseForApp(this: *anyopaque, steam_id: t.CSteamID, app_id: t.AppId) callconv(cc) t.EUserHasLicenseForAppResult {
    const orig = abi.original("ISteamUser_UserHasLicenseForApp", this, @TypeOf(ISteamUser_UserHasLicenseForApp))(this, steam_id, app_id);
    return steam_user.userHasLicense("ISteamUser::UserHasLicenseForApp", smoke.getAppId(), app_id, orig);
}
fn ISteamGameServer_UserHasLicenseForApp(this: *anyopaque, steam_id: t.CSteamID, app_id: t.AppId) callconv(cc) t.EUserHasLicenseForAppResult {
    const orig = abi.original("ISteamGameServer_UserHasLicenseForApp", this, @TypeOf(ISteamGameServer_UserHasLicenseForApp))(this, steam_id, app_id);
    return steam_user.userHasLicense("ISteamGameServer::UserHasLicenseForApp", smoke.getAppId(), app_id, orig);
}

// ─── ISteamInventory ──────────────────────────────────────────────────────────

fn ISteamInventory_GetResultStatus(this: *anyopaque, handle: t.SteamInventoryResult) callconv(cc) t.EResult {
    return abi.original("ISteamInventory_GetResultStatus", this, @TypeOf(ISteamInventory_GetResultStatus))(this, handle);
}
fn ISteamInventory_GetResultItems(this: *anyopaque, handle: t.SteamInventoryResult, items: [*c]t.SteamItemDetails, count: [*c]u32) callconv(cc) bool {
    // On the fill pass, `count` holds the size of the game's buffer until the original call
    // overwrites it with the real item count.
    const capacity: u32 = if (items != null and count != null) count.* else 0;
    const ok = abi.original("ISteamInventory_GetResultItems", this, @TypeOf(ISteamInventory_GetResultItems))(this, handle, items, count);
    if (!ok or count == null) return ok;
    steam_inventory.getResultItems(items, count, capacity, .{ .context = this, .get = getItemDefinitionIds });
    return ok;
}

/// Steam's `GetItemDefinitionIDs`, in the shape `steam_inventory.getResultItems` calls it.
fn getItemDefinitionIds(this: *anyopaque, ids: ?[*]t.SteamItemDef, count: *u32) bool {
    return abi.original("ISteamInventory_GetItemDefinitionIDs", this, @TypeOf(ISteamInventory_GetItemDefinitionIDs))(this, ids, count);
}
fn ISteamInventory_GetAllItems(this: *anyopaque, handle: [*c]t.SteamInventoryResult) callconv(cc) bool {
    return abi.original("ISteamInventory_GetAllItems", this, @TypeOf(ISteamInventory_GetAllItems))(this, handle);
}
fn ISteamInventory_GetItemsByID(this: *anyopaque, handle: [*c]t.SteamInventoryResult, ids: [*c]const t.SteamItemInstanceId, count: u32) callconv(cc) bool {
    return abi.original("ISteamInventory_GetItemsByID", this, @TypeOf(ISteamInventory_GetItemsByID))(this, handle, ids, count);
}
fn ISteamInventory_SerializeResult(this: *anyopaque, handle: t.SteamInventoryResult, buf: ?*anyopaque, size: [*c]u32) callconv(cc) bool {
    return abi.original("ISteamInventory_SerializeResult", this, @TypeOf(ISteamInventory_SerializeResult))(this, handle, buf, size);
}
fn ISteamInventory_GetItemDefinitionIDs(this: *anyopaque, ids: [*c]t.SteamItemDef, count: [*c]u32) callconv(cc) bool {
    return abi.original("ISteamInventory_GetItemDefinitionIDs", this, @TypeOf(ISteamInventory_GetItemDefinitionIDs))(this, ids, count);
}
fn ISteamInventory_CheckResultSteamID(this: *anyopaque, handle: t.SteamInventoryResult, expected: t.CSteamID) callconv(cc) bool {
    _ = this;
    _ = handle;
    _ = expected;
    return steam_inventory.checkResultSteamId();
}
// zlinter-enable function_naming max_positional_args

// ─── hook map ─────────────────────────────────────────────────────────────────

fn entry(comptime interface: []const u8, comptime function: []const u8, target: *const anyopaque) interfaces.HookEntry {
    return .{ .function = function, .key = interface ++ "_" ++ function, .target = target };
}

/// The interface families smoke hooks and the virtuals to redirect on each. Mirrors the
/// reference `get_virtual_hook_map`; fallback versions are the lowest each layout supports.
pub const hook_groups: []const interfaces.HookGroup = &.{
    .{ .prefix = "STEAMAPPS_INTERFACE_VERSION", .fallback = "STEAMAPPS_INTERFACE_VERSION008", .entries = &.{
        entry("ISteamApps", "BIsSubscribedApp", @ptrCast(&ISteamApps_BIsSubscribedApp)),
        entry("ISteamApps", "BIsDlcInstalled", @ptrCast(&ISteamApps_BIsDlcInstalled)),
        entry("ISteamApps", "GetDLCCount", @ptrCast(&ISteamApps_GetDLCCount)),
        entry("ISteamApps", "BGetDLCDataByIndex", @ptrCast(&ISteamApps_BGetDLCDataByIndex)),
    } },
    .{ .prefix = interfaces.steam_client, .fallback = "SteamClient021", .entries = &.{
        entry("ISteamClient", "GetISteamApps", @ptrCast(&ISteamClient_GetISteamApps)),
        entry("ISteamClient", "GetISteamUser", @ptrCast(&ISteamClient_GetISteamUser)),
        entry("ISteamClient", "GetISteamGenericInterface", @ptrCast(&ISteamClient_GetISteamGenericInterface)),
        entry("ISteamClient", "GetISteamInventory", @ptrCast(&ISteamClient_GetISteamInventory)),
    } },
    .{ .prefix = "SteamGameServer", .fallback = "SteamGameServer015", .entries = &.{
        entry("ISteamGameServer", "UserHasLicenseForApp", @ptrCast(&ISteamGameServer_UserHasLicenseForApp)),
    } },
    .{ .prefix = "STEAMINVENTORY_INTERFACE_V", .fallback = "STEAMINVENTORY_INTERFACE_V003", .entries = &.{
        entry("ISteamInventory", "GetResultStatus", @ptrCast(&ISteamInventory_GetResultStatus)),
        entry("ISteamInventory", "GetResultItems", @ptrCast(&ISteamInventory_GetResultItems)),
        entry("ISteamInventory", "CheckResultSteamID", @ptrCast(&ISteamInventory_CheckResultSteamID)),
        entry("ISteamInventory", "GetAllItems", @ptrCast(&ISteamInventory_GetAllItems)),
        entry("ISteamInventory", "GetItemsByID", @ptrCast(&ISteamInventory_GetItemsByID)),
        entry("ISteamInventory", "SerializeResult", @ptrCast(&ISteamInventory_SerializeResult)),
        entry("ISteamInventory", "GetItemDefinitionIDs", @ptrCast(&ISteamInventory_GetItemDefinitionIDs)),
    } },
    .{ .prefix = "SteamUser", .fallback = "SteamUser023", .entries = &.{
        entry("ISteamUser", "UserHasLicenseForApp", @ptrCast(&ISteamUser_UserHasLicenseForApp)),
    } },
};
