//! Steamworks scalar types and the DLC/entitlement value types. The full interface
//! vtable layouts are modeled separately; this holds the small
//! shared typedefs the rest of the code speaks in.

const std = @import("std");

pub const AppId = u32;
pub const HSteamPipe = u32;
pub const HSteamUser = u32;
pub const SteamInventoryResult = u32;
pub const SteamItemInstanceId = u64;
pub const SteamItemDef = u32;
pub const CSteamID = u64;

/// See steamclientpublic.h for the full set; only the values smoke inspects are modeled.
pub const EResult = enum(c_int) {
    none = 0,
    ok = 1,
    fail = 2,
};

pub const EUserHasLicenseForAppResult = enum(c_int) {
    has_license = 0,
    does_not_have_license = 1,
    no_auth = 2,
};

pub const SteamItemDetails = extern struct {
    item_id: SteamItemInstanceId,
    definition: u32,
    quantity: u16,
    flags: u16,
};

/// A single DLC as it appears in the entitlement JSON: `appid` and `name` are strings
/// (the property names must match the Steam Web API response verbatim).
pub const Dlc = struct {
    appid: []const u8,
    name: []const u8,

    pub fn id(self: Dlc) std.fmt.ParseIntError!AppId {
        return std.fmt.parseInt(AppId, self.appid, 10);
    }
};

/// A DLC resolved to its numeric id, the shape the aggregated per-app list and the
/// interface logic speak in (the curated/cache JSON keeps ids as strings; config keeps
/// them numeric — both project into this).
pub const ResolvedDlc = struct { id: AppId, name: []const u8 };

/// dlc-id (string) → display name. The inner JSON object of `App`, shared by the curated
/// GitHub list and the on-disk cache.
pub const DlcNameMap = std.json.ArrayHashMap([]const u8);

/// One app's DLCs in the curated/cache JSON: `{ "dlcs": { "<dlcid>": "<name>" } }`.
pub const App = struct { dlcs: DlcNameMap = .{} };

/// app-id (string) → `App`. Top-level shape of the curated GitHub list and the cache file.
pub const AppDlcNameMap = std.json.ArrayHashMap(App);

/// Project `apps` down to `app_id`'s DLCs as a flat `ResolvedDlc` list (empty if the app
/// is absent or carries no DLCs). The slice is owned by `gpa`; the names borrow `apps`.
pub fn dlcsFromApps(gpa: std.mem.Allocator, apps: AppDlcNameMap, app_id: AppId) std.mem.Allocator.Error![]ResolvedDlc {
    var id_buf: [16]u8 = undefined;
    // zlinter-disable-next-line no_swallow_error - an AppId has at most 10 digits, so the buffer fits it
    const key = std.mem.print(&id_buf, "{d}", .{app_id}) catch unreachable;
    const app = apps.map.get(key) orelse return &.{};

    var out = try gpa.alloc(ResolvedDlc, app.dlcs.map.count());
    errdefer gpa.free(out);
    var it = app.dlcs.map.iterator();
    var i: usize = 0;
    while (it.next()) |kv| : (i += 1) {
        out[i] = .{ .id = std.fmt.parseInt(AppId, kv.key_ptr.*, 10) catch continue, .name = kv.value_ptr.* };
    }
    return out[0..i];
}

/// Build the `dlc-id → name` map that the cache persists from an aggregated DLC list.
/// Keys/values borrow `dlcs`; the map allocates from `gpa`.
pub fn dlcMapFromList(gpa: std.mem.Allocator, dlcs: []const ResolvedDlc) std.mem.Allocator.Error!DlcNameMap {
    var map: DlcNameMap = .{};
    errdefer map.deinit(gpa);
    var id_buf: [16]u8 = undefined;
    for (dlcs) |dlc| {
        // zlinter-disable-next-line no_swallow_error - an AppId has at most 10 digits, so the buffer fits it
        const key = std.mem.print(&id_buf, "{d}", .{dlc.id}) catch unreachable;
        try map.map.put(gpa, try gpa.dupe(u8, key), dlc.name);
    }
    return map;
}

test "Dlc.id parses the decimal appid string" {
    const d = Dlc{ .appid = "480", .name = "Spacewar DLC" };
    try std.testing.expectEqual(@as(AppId, 480), try d.id());
}

test "dlcsFromApps projects the matching app's DLCs and skips absent apps" {
    const src =
        \\{ "480": { "dlcs": { "1": "DLC One", "2": "DLC Two" } },
        \\  "70":  { "dlcs": { "7": "Other" } } }
    ;
    const parsed = try std.json.parseFromSlice(AppDlcNameMap, std.testing.allocator, src, .{});
    defer parsed.deinit();

    const dlcs = try dlcsFromApps(std.testing.allocator, parsed.value, 480);
    defer std.testing.allocator.free(dlcs);
    try std.testing.expectEqual(@as(usize, 2), dlcs.len);
    try std.testing.expectEqual(@as(AppId, 1), dlcs[0].id);
    try std.testing.expectEqualStrings("DLC Two", dlcs[1].name);

    const none = try dlcsFromApps(std.testing.allocator, parsed.value, 999);
    defer std.testing.allocator.free(none);
    try std.testing.expectEqual(@as(usize, 0), none.len);
}

test "dlcMapFromList round-trips through dlcsFromApps" {
    const list = [_]ResolvedDlc{ .{ .id = 11, .name = "Eleven" }, .{ .id = 22, .name = "Twenty-two" } };
    var map = try dlcMapFromList(std.testing.allocator, &list);
    defer {
        for (map.map.keys()) |k| std.testing.allocator.free(k);
        map.deinit(std.testing.allocator);
    }
    try std.testing.expectEqual(@as(usize, 2), map.map.count());
    try std.testing.expectEqualStrings("Eleven", map.map.get("11").?);
    try std.testing.expectEqualStrings("Twenty-two", map.map.get("22").?);
}
