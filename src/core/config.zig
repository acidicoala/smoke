//! The user-facing config, parsed from `smoke.config.zon` via `pouch.config` (ZON, not
//! JSON — config is our own data; foreign HTTP/API bodies use std.json). The dynamic-key
//! maps of the original JSON config become ZON-friendly slices of key/value structs,
//! resolved by linear lookup at query time (the lists are short).

const std = @import("std");

const pouch = @import("pouch");
const logger = pouch.logger;

const types = @import("types.zig");

/// How a given app or DLC should be reported to the game.
pub const AppStatus = enum {
    /// No explicit status configured — defer to the original Steam result.
    undefined,
    /// Defer to the original Steam result.
    original,
    /// Always report as owned/installed.
    unlocked,
    /// Always report as not owned/installed.
    locked,
};

/// An `app/dlc id → status` override entry (ZON shape of the original JSON map).
pub const StatusEntry = struct { id: types.AppId, status: AppStatus };

/// One extra DLC injected for an app: its id and display name.
pub const ExtraDlc = struct { id: types.AppId, name: []const u8 };

/// Extra DLCs grouped by their owning app (ZON shape of `extra_dlcs`).
pub const ExtraDlcApp = struct { app_id: types.AppId, dlcs: []const ExtraDlc = &.{} };

pub const Config = struct {
    version: u32 = 4,
    logging: bool = false,
    default_app_status: AppStatus = .unlocked,
    auto_inject_inventory: bool = true,
    override_app_status: []const StatusEntry = &.{},
    override_dlc_status: []const StatusEntry = &.{},
    extra_dlcs: []const ExtraDlcApp = &.{},
    extra_inventory_items: []const types.SteamItemDef = &.{},
};

// The active config. `load` replaces it, and so can a test.
var current: Config = .{};

/// Parse the ZON file at `path` into the active config. A missing or malformed file leaves
/// the defaults in place, with a warning. Strings in the config are allocated in `arena`.
pub fn load(arena: std.mem.Allocator, path: []const u8) void {
    current = pouch.config.parse(Config, arena, path, .{}) catch |e| blk: {
        logger.warn("config parse failed ({t}); using defaults", .{ .src = @src(), .args = .{e} });
        break :blk .{};
    };
}

pub fn get() *Config {
    return &current;
}

/// The configured status for `id` in `entries`, or null if unconfigured.
fn statusFor(entries: []const StatusEntry, id: types.AppId) ?AppStatus {
    for (entries) |e| {
        if (e.id == id) return e.status;
    }
    return null;
}

/// Resolve whether `dlc_id` (of `app_id`) should report as unlocked, honoring the status
/// precedence: a DLC-specific override beats an app-wide override beats the default. For the
/// `original`/`undefined` statuses the caller's actual Steam result (`original_result`) is
/// used. (A deliberate deviation from the C++ closure: these virtuals are pure queries, so
/// the original is evaluated eagerly by the caller rather than lazily.)
pub fn isDlcUnlocked(app_id: types.AppId, dlc_id: types.AppId, original_result: bool) bool {
    var status = current.default_app_status;
    if (statusFor(current.override_app_status, app_id)) |s| status = s;
    if (statusFor(current.override_dlc_status, dlc_id)) |s| status = s;
    return switch (status) {
        .unlocked => true,
        .locked => false,
        .original, .undefined => original_result,
    };
}

/// Whether the config can report any DLC of `app_id` as unlocked that Steam does not: the app's
/// status unlocks, a DLC override unlocks (an override does not name its app, so any counts),
/// or the app has extra DLC. When it cannot, Steam's DLC list is served unchanged.
pub fn mayUnlockDlc(app_id: types.AppId) bool {
    var status = current.default_app_status;
    if (statusFor(current.override_app_status, app_id)) |s| status = s;
    if (status == .unlocked) return true;
    for (current.override_dlc_status) |entry| {
        if (entry.status == .unlocked) return true;
    }
    return extraDlcs(app_id).len != 0;
}

/// The configured extra DLCs for `app_id`, or an empty slice.
pub fn extraDlcs(app_id: types.AppId) []const ExtraDlc {
    for (current.extra_dlcs) |app| {
        if (app.app_id == app_id) return app.dlcs;
    }
    return &.{};
}

// ─── tests ──────────────────────────────────────────────────────────────────

fn parse(arena: std.mem.Allocator, src: [:0]const u8) !Config {
    return pouch.config.fromSlice(Config, arena, src);
}

test "defaults: empty config unlocks everything via default_app_status" {
    current = .{};
    try std.testing.expect(isDlcUnlocked(480, 1234, false)); // default unlocked → true despite original false
    try std.testing.expectEqual(@as(usize, 0), extraDlcs(480).len);
}

test "mayUnlockDlc follows the app status, unlocking DLC overrides, and extra DLC" {
    defer current = .{};
    current = .{};
    try std.testing.expect(mayUnlockDlc(480)); // the default unlocks
    current = .{ .default_app_status = .original };
    try std.testing.expect(!mayUnlockDlc(480));
    current = .{ .default_app_status = .original, .override_app_status = &.{.{ .id = 480, .status = .unlocked }} };
    try std.testing.expect(mayUnlockDlc(480));
    try std.testing.expect(!mayUnlockDlc(620));
    current = .{ .default_app_status = .locked, .override_dlc_status = &.{.{ .id = 5, .status = .unlocked }} };
    try std.testing.expect(mayUnlockDlc(620));
    current = .{ .default_app_status = .locked, .extra_dlcs = &.{.{ .app_id = 480, .dlcs = &.{.{ .id = 10, .name = "x" }} }} };
    try std.testing.expect(mayUnlockDlc(480));
    try std.testing.expect(!mayUnlockDlc(620));
}

test "status precedence: dlc override beats app override beats default" {
    current = .{
        .default_app_status = .locked,
        .override_app_status = &.{.{ .id = 480, .status = .unlocked }},
        .override_dlc_status = &.{.{ .id = 5, .status = .locked }},
    };
    defer current = .{};
    // app 480 overridden unlocked
    try std.testing.expect(isDlcUnlocked(480, 999, false));
    // dlc 5 overridden locked, beating the app-wide unlock
    try std.testing.expect(!isDlcUnlocked(480, 5, true));
    // unknown app falls to default (locked)
    try std.testing.expect(!isDlcUnlocked(123, 999, true));
}

test "original/undefined statuses defer to the supplied original result" {
    current = .{ .default_app_status = .original };
    defer current = .{};
    try std.testing.expect(isDlcUnlocked(1, 2, true));
    try std.testing.expect(!isDlcUnlocked(1, 2, false));
}

test "parse ZON config with maps and lists" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const cfg = try parse(arena.allocator(),
        \\.{
        \\    .logging = true,
        \\    .default_app_status = .original,
        \\    .override_app_status = .{ .{ .id = 1234, .status = .unlocked } },
        \\    .override_dlc_status = .{ .{ .id = 56, .status = .locked } },
        \\    .extra_inventory_items = .{ 9876, 8765 },
        \\    .extra_dlcs = .{
        \\        .{ .app_id = 1234, .dlcs = .{ .{ .id = 56, .name = "Example DLC" } } },
        \\    },
        \\}
    );
    try std.testing.expect(cfg.logging);
    try std.testing.expectEqual(AppStatus.original, cfg.default_app_status);
    try std.testing.expectEqual(@as(usize, 1), cfg.override_app_status.len);
    try std.testing.expectEqual(@as(types.AppId, 1234), cfg.override_app_status[0].id);
    try std.testing.expectEqual(@as(usize, 2), cfg.extra_inventory_items.len);
    try std.testing.expectEqual(@as(types.SteamItemDef, 9876), cfg.extra_inventory_items[0]);
    try std.testing.expectEqualStrings("Example DLC", cfg.extra_dlcs[0].dlcs[0].name);
}

test "extraDlcs returns the matching app's DLCs" {
    current = .{ .extra_dlcs = &.{
        .{ .app_id = 480, .dlcs = &.{ .{ .id = 1, .name = "A" }, .{ .id = 2, .name = "B" } } },
    } };
    defer current = .{};
    try std.testing.expectEqual(@as(usize, 2), extraDlcs(480).len);
    try std.testing.expectEqualStrings("B", extraDlcs(480)[1].name);
    try std.testing.expectEqual(@as(usize, 0), extraDlcs(999).len);
}

test "the shipped sample smoke.config.zon parses to the documented defaults" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const src: [:0]const u8 = @embedFile("sample_config");
    const cfg = try pouch.config.fromSlice(Config, arena.allocator(), src);
    // The sample ships the defaults uncommented (example overrides are commented out), so a
    // user who drops it in unmodified gets exactly the no-config behavior.
    try std.testing.expectEqual(@as(u32, 4), cfg.version);
    try std.testing.expect(!cfg.logging);
    try std.testing.expectEqual(AppStatus.unlocked, cfg.default_app_status);
    try std.testing.expect(cfg.auto_inject_inventory);
    try std.testing.expectEqual(@as(usize, 0), cfg.override_app_status.len);
    try std.testing.expectEqual(@as(usize, 0), cfg.override_dlc_status.len);
    try std.testing.expectEqual(@as(usize, 0), cfg.extra_dlcs.len);
    try std.testing.expectEqual(@as(usize, 0), cfg.extra_inventory_items.len);
}
