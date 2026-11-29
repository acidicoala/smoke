//! Best-effort update check: fetch the latest GitHub release tag and log when it is newer
//! than the running build. Any network or parse failure is swallowed — this never affects
//! the host.

const std = @import("std");
const pouch = @import("pouch");
const logger = pouch.logger;

const core = @import("smoke");
const globals = core.globals;
const http = core.http;

const latest_release_url = "https://api.github.com/repos/acidicoala/smoke/releases/latest";

const Release = struct { tag_name: []const u8 = "" };

/// Fetch the latest release tag and log whether a newer version is available. Best-effort:
/// returns quietly on any error.
pub fn check(gpa: std.mem.Allocator) void {
    const parsed = http.getJson(Release, gpa, latest_release_url) catch |e| {
        logger.debug("update check failed: {t}", .{ .src = @src(), .args = .{e} });
        return;
    };
    defer parsed.deinit();

    const latest = parsed.value.tag_name;
    if (latest.len == 0) return;

    if (isNewer(latest, globals.project_version)) {
        logger.warn("a newer release is available: {s} (running {s})", .{
            .src = @src(),
            .args = .{ latest, globals.project_version },
        });
    } else {
        logger.info("up to date (latest {s}, running {s})", .{
            .src = @src(),
            .args = .{ latest, globals.project_version },
        });
    }
}

/// Whether release tag `latest` names a strictly newer version than `current`. A leading `v`
/// is tolerated; both are parsed as semver (so pre-releases order correctly, `1.2.0-rc1` <
/// `1.2.0`). A tag that is not strict `major.minor.patch` is treated as not newer.
pub fn isNewer(latest: []const u8, current: []const u8) bool {
    const a = parse(latest) orelse return false;
    const b = parse(current) orelse return false;
    return a.order(b) == .gt;
}

fn parse(version: []const u8) ?std.SemanticVersion {
    var v = version;
    if (v.len > 0 and (v[0] == 'v' or v[0] == 'V')) v = v[1..];
    return std.SemanticVersion.parse(v) catch null;
}

// ─── tests ──────────────────────────────────────────────────────────────────

test "isNewer compares dotted components, ignoring a leading v" {
    try std.testing.expect(isNewer("v1.2.4", "1.2.3"));
    try std.testing.expect(isNewer("2.0.0", "1.9.9"));
    try std.testing.expect(isNewer("1.3.0", "v1.2.9"));
    try std.testing.expect(!isNewer("1.2.3", "1.2.3"));
    try std.testing.expect(!isNewer("v1.2.3", "1.2.4"));
    try std.testing.expect(!isNewer("0.9.0", "1.0.0"));
}

test "isNewer treats non-semver tags as not-newer and orders pre-releases" {
    // A tag that isn't strict major.minor.patch never counts as an update (safe default).
    try std.testing.expect(!isNewer("1.1", "1.0.9"));
    try std.testing.expect(!isNewer("v2", "1.9.9"));
    try std.testing.expect(!isNewer("not-a-version", "1.0.0"));
    // Semver pre-release ordering: 1.2.0-rc1 precedes the 1.2.0 release.
    try std.testing.expect(!isNewer("1.2.0-rc1", "1.2.0"));
    try std.testing.expect(isNewer("1.2.0", "1.2.0-rc1"));
    try std.testing.expect(isNewer("1.2.5-rc1", "1.2.0"));
}
