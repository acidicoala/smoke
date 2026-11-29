//! Uses the `smoke` module the way a project that embeds smoke's logic does: it sets the
//! config, installs no hooks of smoke's, and asks the core for each answer, passing Steam's
//! original answer or a callback to the original function.

const std = @import("std");
const smoke = @import("smoke");

const t = smoke.types;

test "the core answers ownership queries from the config and Steam's original answer" {
    defer smoke.config.get().* = .{};
    smoke.config.get().* = .{
        .default_app_status = .locked,
        .override_dlc_status = &.{.{ .id = 11, .status = .unlocked }},
    };

    try std.testing.expect(smoke.steam_apps.isDlcUnlocked("BIsDlcInstalled", 480, 11, false));
    try std.testing.expect(!smoke.steam_apps.isDlcUnlocked("BIsDlcInstalled", 480, 12, true));
    try std.testing.expectEqual(
        t.EUserHasLicenseForAppResult.has_license,
        smoke.steam_user.userHasLicense("UserHasLicenseForApp", 480, 11, .does_not_have_license),
    );
}

test "the core fills a DLC entry through callbacks to Steam's originals" {
    defer smoke.config.get().* = .{};
    smoke.config.get().* = .{ .default_app_status = .unlocked };

    // A consumer's own hook state: here, a fake Steam with one DLC that the user lacks.
    const Steam = struct {
        fn getData(_: *anyopaque, index: c_int, p_dlc_id: *t.AppId, p_available: *bool, p_name: [*c]u8, size: c_int) bool {
            if (index != 0) return false;
            p_dlc_id.* = 11;
            p_available.* = false;
            smoke.steam_apps.writeDlcName(p_name, size, "Soundtrack");
            return true;
        }
        fn isSubscribed(_: *anyopaque, _: t.AppId) bool {
            return false;
        }
    };
    var instance: u8 = 0;
    var id: t.AppId = 0;
    var available = false;
    var name: [32]u8 = undefined;
    try std.testing.expect(smoke.steam_apps.getDlcDataByIndex(480, 0, &id, &available, &name, name.len, .{
        .context = &instance,
        .get_data = Steam.getData,
        .is_subscribed = Steam.isSubscribed,
    }));
    try std.testing.expectEqual(@as(t.AppId, 11), id);
    try std.testing.expect(available);
    try std.testing.expectEqualStrings("Soundtrack", std.mem.sliceTo(&name, 0));
}
