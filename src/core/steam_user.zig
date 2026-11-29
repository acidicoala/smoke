//! ISteamUser / ISteamGameServer license logic: turn the original `UserHasLicenseForApp`
//! result into smoke's answer, honoring the config unlock precedence. A `NoAuth` original is
//! passed through untouched (smoke can't fabricate authentication).

const std = @import("std");
const pouch = @import("pouch");
const logger = pouch.logger;

const config = @import("config.zig");
const t = @import("types.zig");

/// Decide the license result for `dlc_id` of `app_id` from the `original` result. `NoAuth`
/// passes through; otherwise the config decision (with the original treated as "has license")
/// maps to `has_license` / `does_not_have_license`.
pub fn userHasLicense(
    function_name: []const u8,
    app_id: t.AppId,
    dlc_id: t.AppId,
    original: t.EUserHasLicenseForAppResult,
) t.EUserHasLicenseForAppResult {
    if (original == .no_auth) {
        logger.warn("{s} -> dlc {d}: NoAuth", .{ .src = @src(), .args = .{ function_name, dlc_id } });
        return .no_auth;
    }

    const has_license = config.isDlcUnlocked(app_id, dlc_id, original == .has_license);
    logger.info("{s} -> dlc {d}, hasLicense: {}", .{
        .src = @src(),
        .args = .{ function_name, dlc_id, has_license },
    });
    return if (has_license) .has_license else .does_not_have_license;
}

// ─── tests ──────────────────────────────────────────────────────────────────

test "userHasLicense: NoAuth passes through untouched" {
    config.get().* = .{ .default_app_status = .unlocked };
    defer config.get().* = .{};
    try std.testing.expectEqual(t.EUserHasLicenseForAppResult.no_auth, userHasLicense("f", 480, 1, .no_auth));
}

test "userHasLicense: unlocked config grants a license the original denied" {
    config.get().* = .{ .default_app_status = .unlocked };
    defer config.get().* = .{};
    try std.testing.expectEqual(
        t.EUserHasLicenseForAppResult.has_license,
        userHasLicense("f", 480, 1, .does_not_have_license),
    );
}

test "userHasLicense: original status defers to the supplied original" {
    config.get().* = .{ .default_app_status = .original };
    defer config.get().* = .{};
    try std.testing.expectEqual(
        t.EUserHasLicenseForAppResult.does_not_have_license,
        userHasLicense("f", 480, 1, .does_not_have_license),
    );
    try std.testing.expectEqual(
        t.EUserHasLicenseForAppResult.has_license,
        userHasLicense("f", 480, 1, .has_license),
    );
}
