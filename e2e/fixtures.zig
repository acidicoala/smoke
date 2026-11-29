//! The e2e fixtures: each one a config, the game it acts as, and the answers that the
//! config must produce for that game's real Steam data.

const std = @import("std");

/// Spacewar: free, so any signed-in account can start a session for it.
pub const spacewar: u32 = 480;

/// The real games that some fixtures act as. Which games the developer owns is private, so
/// the build reads them from `private/e2e.zon`, which lives only in the private monorepo.
/// A fixture whose game is missing does not run. The account needs a license for each game.
pub const Games = struct {
    many_dlc: ?ManyDlc = null,
    /// A game with many inventory item definitions, to test inventory injection with real data.
    inventory: ?u32 = null,
};

/// A game with far more DLC than the 64 not-owned DLC that Steam lists, so that most of the
/// list comes from smoke.
pub const ManyDlc = struct {
    app_id: u32,
    /// The fewest entries the list may have: the DLC known when the data was written.
    min_count: u32,
    /// DLC that must be in the list and owned, such as one that Steam leaves out of its list.
    contains: []const u32,
};

/// Which entry of `Games` a fixture acts as.
pub const Game = enum { many_dlc, inventory };

/// Spacewar's own DLC. An account that does not own them shows a real not-owned to owned change.
pub const dlc_a: u32 = 447130;

pub const dlc_b: u32 = 110902;

pub const Expect = struct { dlc: u32, owned: bool };

pub const Fixture = struct {
    name: []const u8,
    /// The `smoke.config.zon` staged next to smoke. Logging is on so a failure leaves a log.
    config: []const u8,
    expect: []const Expect,
    /// Remove `SteamAppId` after `SteamAPI_InitFlat`, which sets it from `steam_appid.txt`.
    /// smoke reads the AppID at its first decision, so it must then ask steamclient.
    hide_app_id: bool = false,
    /// Also enumerate the DLC list with `GetDLCCount` and `BGetDLCDataByIndex`, and expect
    /// exactly these DLC, in any order, with `owned` as each one's availability flag.
    dlc_list: ?[]const Expect = null,
    path: Path = .flat,
    /// Start an auth session for the client's own Steam ID first, so that Steam gives
    /// `UserHasLicenseForApp` a real answer instead of `NoAuth`.
    auth_session: bool = false,
    /// Also start a game server in the same process, as a listen server does, validate the
    /// client's ticket on it, and check `ISteamGameServer::UserHasLicenseForApp` for `expect`.
    game_server: bool = false,
    /// Also request all inventory items and check what smoke adds to the result.
    inventory: ?Inventory = null,
    /// Also walk the DLC list of the `many_dlc` game, and check every entry.
    dlc_walk: ?DlcWalk = null,
    /// Run the fixture a second time in the same folder, with the hosts of smoke's DLC lists
    /// blocked. The checks must pass again from smoke's disk cache.
    offline_rerun: bool = false,
    /// Also run the fixture with smoke in hook mode, once for each hook variant.
    hook: bool = false,
    /// The real game that the session acts as, from `Games`. Spacewar if null.
    game: ?Game = null,
};

/// A game's walk over the DLC list: `GetDLCCount`, then for each index `BGetDLCDataByIndex`,
/// `BIsSubscribedApp`, and `BIsDlcInstalled`. With `.unlocked`, every entry must be available,
/// subscribed, and installed, and no DLC may appear twice.
pub const DlcWalk = struct {
    /// How many times to walk the list. Each walk must give the same list.
    passes: u32,
};

/// A fixture's data with its game filled in from `Games`.
pub const Resolved = struct {
    app_id: u32,
    expect: []const Expect,
    /// The `many_dlc` game's list, for a fixture with `dlc_walk`.
    min_count: u32 = 0,
    contains: []const u32 = &.{},
};

/// `fixture` with the data of its game, or null if `games` does not have that game.
pub fn resolve(arena: std.mem.Allocator, fixture: Fixture, games: Games) !?Resolved {
    const game = fixture.game orelse return .{ .app_id = spacewar, .expect = fixture.expect };
    switch (game) {
        .inventory => return .{ .app_id = games.inventory orelse return null, .expect = fixture.expect },
        .many_dlc => {
            const many = games.many_dlc orelse return null;
            // Each listed DLC must also answer as owned.
            const expect = try arena.alloc(Expect, fixture.expect.len + many.contains.len);
            @memcpy(expect[0..fixture.expect.len], fixture.expect);
            for (expect[fixture.expect.len..], many.contains) |*e, dlc| e.* = .{ .dlc = dlc, .owned = true };
            return .{ .app_id = many.app_id, .expect = expect, .min_count = many.min_count, .contains = many.contains };
        },
    }
}

pub const Inventory = struct {
    /// `extra_inventory_items`, which must come last in the result.
    extra: []const u32 = &.{},
    /// `auto_inject_inventory`: load the app's item definitions first, as a game does, and
    /// expect one item for each of them in the result.
    auto: bool = false,
};

/// How smoke comes into the client's process.
pub const Variant = enum {
    /// smoke under the Steamworks name, in front of the genuine library with `_o`.
    proxy,
    /// `proxy` again in the same folder, with the hosts of smoke's DLC lists blocked.
    offline,
    /// Hook mode, with smoke loaded before the genuine library: through `LD_PRELOAD` on
    /// Linux, and loaded first on Windows, as a loader DLL does.
    preload,
    /// `preload` in a client that links `libsteam_api.so` directly. Linux only.
    linked,
    /// Hook mode, with smoke loaded after `SteamAPI_InitFlat`, when the client already holds
    /// its interfaces.
    late,

    /// The variants that put smoke in hook mode, on a Windows or a Linux target.
    pub fn hookVariants(windows: bool) []const Variant {
        return if (windows) &.{ .preload, .late } else &.{ .preload, .linked, .late };
    }

    pub fn isHook(v: Variant) bool {
        return switch (v) {
            .proxy, .offline => false,
            .preload, .linked, .late => true,
        };
    }
};

/// How the client reaches `ISteamApps`.
pub const Path = enum {
    /// The flat API of current SDKs: `SteamInternal_FindOrCreateUserInterface` for
    /// `STEAMAPPS_INTERFACE_VERSION009`, then the `SteamAPI_ISteamApps_*` functions.
    flat,
    /// What older games do: `SteamInternal_CreateInterface("SteamClient017")`, then
    /// `GetISteamApps` for `STEAMAPPS_INTERFACE_VERSION008`, then direct steamworks.vtable calls.
    steamclient017,
    /// What some games with many DLC do: `SteamInternal_FindOrCreateUserInterface` for
    /// `STEAMAPPS_INTERFACE_VERSION008`, then direct vtable calls.
    user_interface008,
};

/// An older Steamworks SDK whose genuine library some fixtures also run with. Each one asks
/// steamclient for its own interface versions, on its own entry path.
pub const Sdk = struct {
    /// The version in the archive name, and in the folder `e2e/steamworks_sdk_<version>`.
    version: []const u8,
    access: Access,
    /// The interface versions that the library asks steamclient for.
    client: [:0]const u8,
    apps: [:0]const u8,
    user: [:0]const u8,
    /// Whether the SDK has Linux libraries that start a session with the current Steam client.
    /// SDK 1.12 has only a 32-bit one, and it cannot find the Steam client, with smoke or
    /// without it.
    linux: bool = true,
};

/// How a game of an older SDK reaches `ISteamApps` and `ISteamUser`.
pub const Access = enum {
    /// `SteamAPI_Init`, then the exported `SteamApps()` and `SteamUser()`, up to SDK 1.36.
    exported,
    /// `SteamAPI_Init`, then `SteamInternal_CreateInterface` for the ISteamClient, then its
    /// `GetISteamApps` and `GetISteamUser`, as in SDKs 1.37 to 1.42.
    create_interface,
    /// `SteamAPI_InitSafe`, then `SteamInternal_FindOrCreateUserInterface`, as in SDKs 1.43
    /// to 1.58a. SDK 1.58a makes `SteamAPI_Init` inline, so its library does not export it.
    user_interface,
};

/// One SDK for each pair of entry path and vtable layout of the hooked functions that a
/// supported target can load. The SDKs before 1.12 have only a 32-bit Windows library and
/// no `GetDLCCount`. SDK 1.65 is the default of every fixture.
pub const sdks = [_]Sdk{
    .{ .version = "112", .access = .exported, .client = "SteamClient010", .apps = "STEAMAPPS_INTERFACE_VERSION004", .user = "SteamUser014", .linux = false },
    .{ .version = "131", .access = .exported, .client = "SteamClient016", .apps = "STEAMAPPS_INTERFACE_VERSION006", .user = "SteamUser017" },
    .{ .version = "142", .access = .create_interface, .client = "SteamClient017", .apps = "STEAMAPPS_INTERFACE_VERSION008", .user = "SteamUser019" },
    .{ .version = "158a", .access = .user_interface, .client = "SteamClient020", .apps = "STEAMAPPS_INTERFACE_VERSION008", .user = "SteamUser023" },
};

/// The fixtures that also run with each SDK in `sdks`, and the variants they run in. They
/// need only the calls that every SDK has.
pub const sdk_fixtures = [_][]const u8{ "locked", "unlocked", "dlc-list" };
pub const sdk_variants = [_]Variant{ .proxy, .preload, .late };

pub fn findSdk(version: []const u8) ?Sdk {
    for (sdks) |sdk| if (std.mem.eql(u8, sdk.version, version)) return sdk;
    return null;
}

/// Whether `fixture` uses only what an older SDK has.
pub fn runsWithOlderSdk(fixture: Fixture) bool {
    return fixture.path == .flat and !fixture.auth_session and fixture.inventory == null and
        fixture.dlc_walk == null and !fixture.hide_app_id and !fixture.offline_rerun and fixture.game == null and !fixture.game_server;
}

pub const fixtures = [_]Fixture{
    .{
        .name = "locked",
        .config = ".{ .logging = true, .default_app_status = .locked }",
        .expect = &.{ .{ .dlc = dlc_a, .owned = false }, .{ .dlc = dlc_b, .owned = false } },
    },
    .{
        .name = "unlocked",
        .config = ".{ .logging = true, .default_app_status = .unlocked }",
        .expect = &.{ .{ .dlc = dlc_a, .owned = true }, .{ .dlc = dlc_b, .owned = true } },
        .hook = true,
    },
    .{
        // A DLC override beats the default.
        .name = "dlc-override",
        .config =
        \\.{ .logging = true, .default_app_status = .unlocked,
        \\   .override_dlc_status = .{ .{ .id = 447130, .status = .locked } } }
        ,
        .expect = &.{ .{ .dlc = dlc_a, .owned = false }, .{ .dlc = dlc_b, .owned = true } },
    },
    .{
        // An app override beats the default, and a DLC override beats the app override.
        .name = "app-override",
        .config =
        \\.{ .logging = true, .default_app_status = .locked,
        \\   .override_app_status = .{ .{ .id = 480, .status = .unlocked } },
        \\   .override_dlc_status = .{ .{ .id = 110902, .status = .locked } } }
        ,
        .expect = &.{ .{ .dlc = dlc_a, .owned = true }, .{ .dlc = dlc_b, .owned = false } },
    },
    .{
        // Only AppID 480 is unlocked, so the DLC show as owned only if smoke finds 480
        // through steamclient. A failed lookup gives AppID 0, and the default locks it.
        .name = "app-id-from-steamclient",
        .config =
        \\.{ .logging = true, .default_app_status = .locked,
        \\   .override_app_status = .{ .{ .id = 480, .status = .unlocked } } }
        ,
        .expect = &.{ .{ .dlc = dlc_a, .owned = true }, .{ .dlc = dlc_b, .owned = true } },
        .hide_app_id = true,
    },
    .{
        // smoke returns Steam's real answer. Spacewar's DLC are test items that are not for
        // sale, so no account owns them.
        .name = "original",
        .config = ".{ .logging = true, .default_app_status = .original }",
        .expect = &.{ .{ .dlc = dlc_a, .owned = false }, .{ .dlc = dlc_b, .owned = false } },
    },
    .{
        .name = "steamclient017",
        .config =
        \\.{ .logging = true, .default_app_status = .locked,
        \\   .override_dlc_status = .{ .{ .id = 447130, .status = .unlocked } } }
        ,
        .expect = &.{ .{ .dlc = dlc_a, .owned = true }, .{ .dlc = dlc_b, .owned = false } },
        .path = .steamclient017,
    },
    .{
        .name = "inventory-extra",
        .config = ".{ .logging = true, .auto_inject_inventory = false, .extra_inventory_items = .{ 900001, 900002 } }",
        .expect = &.{ .{ .dlc = dlc_a, .owned = true }, .{ .dlc = dlc_b, .owned = true } },
        .inventory = .{ .extra = &.{ 900001, 900002 } },
        .hook = true,
    },
    .{
        .name = "inventory-auto",
        .game = .inventory,
        .config = ".{ .logging = true, .auto_inject_inventory = true }",
        .expect = &.{},
        .inventory = .{ .auto = true },
    },
    .{
        // smoke serves Steam's own list followed by the extra DLC, whatever Steam's count, and
        // each entry's availability flag is its decision.
        .name = "dlc-list",
        .config =
        \\.{ .logging = true, .default_app_status = .unlocked,
        \\   .override_dlc_status = .{ .{ .id = 110902, .status = .locked } },
        \\   .extra_dlcs = .{ .{ .app_id = 480, .dlcs = .{ .{ .id = 999990, .name = "Fixture DLC" } } } } }
        ,
        .expect = &.{ .{ .dlc = dlc_a, .owned = true }, .{ .dlc = dlc_b, .owned = false } },
        .dlc_list = &.{ .{ .dlc = dlc_a, .owned = true }, .{ .dlc = dlc_b, .owned = false }, .{ .dlc = 999990, .owned = true } },
        .hook = true,
    },
    .{
        // The list walked 3 times, as a game can do before its title screen. The walk shows
        // that smoke added the DLC that Steam leaves out of its own list.
        .name = "many-dlc",
        .game = .many_dlc,
        .config = ".{ .logging = true, .default_app_status = .unlocked }",
        .expect = &.{},
        .path = .user_interface008,
        .dlc_walk = .{ .passes = 3 },
    },
    .{
        // The first run fetches the DLC lists and writes smoke's cache. The offline run can
        // then get the whole list from the cache only.
        .name = "dlc-cache",
        .game = .many_dlc,
        .config = ".{ .logging = true, .default_app_status = .unlocked }",
        .expect = &.{},
        .path = .user_interface008,
        .dlc_walk = .{ .passes = 1 },
        .offline_rerun = true,
    },
    .{
        // A multiplayer game's server asks Steam whether each player owns a DLC. The client's
        // own `ISteamUser` answers stay `NoAuth`: the auth session is on the server only.
        .name = "game-server",
        .config =
        \\.{ .logging = true, .default_app_status = .unlocked,
        \\   .override_dlc_status = .{ .{ .id = 110902, .status = .locked } } }
        ,
        .expect = &.{ .{ .dlc = dlc_a, .owned = true }, .{ .dlc = dlc_b, .owned = false } },
        .game_server = true,
        .hook = true,
    },
    .{
        // Last: Steam keeps an auth session for a while after the process exits, and a later
        // fixture would then get real license answers instead of `NoAuth`.
        .name = "auth-session",
        .config =
        \\.{ .logging = true, .default_app_status = .unlocked,
        \\   .override_dlc_status = .{ .{ .id = 110902, .status = .locked } } }
        ,
        .expect = &.{ .{ .dlc = dlc_a, .owned = true }, .{ .dlc = dlc_b, .owned = false } },
        .auth_session = true,
    },
};

pub fn find(name: []const u8) ?*const Fixture {
    for (&fixtures) |*f| if (std.mem.eql(u8, f.name, name)) return f;
    return null;
}

test "resolve fills in a fixture's game, and gives null without it" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const games: Games = .{ .many_dlc = .{ .app_id = 10, .min_count = 100, .contains = &.{ 11, 12 } }, .inventory = 20 };

    const plain = (try resolve(a, find("locked").?.*, .{})).?;
    try std.testing.expectEqual(spacewar, plain.app_id);
    try std.testing.expectEqual(@as(usize, 2), plain.expect.len);

    const many = (try resolve(a, find("many-dlc").?.*, games)).?;
    try std.testing.expectEqual(@as(u32, 10), many.app_id);
    try std.testing.expectEqual(@as(u32, 100), many.min_count);
    try std.testing.expectEqualSlices(Expect, &.{ .{ .dlc = 11, .owned = true }, .{ .dlc = 12, .owned = true } }, many.expect);

    try std.testing.expectEqual(@as(u32, 20), (try resolve(a, find("inventory-auto").?.*, games)).?.app_id);
    try std.testing.expectEqual(@as(?Resolved, null), try resolve(a, find("many-dlc").?.*, .{}));
    try std.testing.expectEqual(@as(?Resolved, null), try resolve(a, find("inventory-auto").?.*, .{}));
}

test "the fixtures for older SDKs exist and use only what every SDK has" {
    for (sdk_fixtures) |name| {
        const fixture = find(name) orelse return error.TestUnknownFixture;
        try std.testing.expect(runsWithOlderSdk(fixture.*));
    }
    for (sdks) |sdk| try std.testing.expectEqual(sdk, findSdk(sdk.version).?);
}
