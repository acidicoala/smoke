//! DLC discovery sources: the curated public entitlements list (GitHub) and the Steam
//! store's ajax DLC list. Both are HTTPS-JSON GETs via `http.getJson`. See PLAN Phase 4.
//!
//! Each source is split into a `fetch*` network wrapper and a `decode*` pure projection so
//! the JSON→`ResolvedDlc` mapping is testable against fixtures without live HTTP. Returned
//! slices (and the names they hold) are owned by the caller's allocator.

const std = @import("std");

const http = @import("http.zig");
const types = @import("types.zig");

pub const Error = error{ FetchFailed, BadResponse, OutOfMemory };

const github_url = "https://raw.githubusercontent.com/" ++
    "acidicoala/public-entitlements/main/steam/v2/dlc.json";

/// The Steam store ajax response: `{ "success": 1, "dlcs": [ { "appid", "name" }, … ] }`.
const SteamResponse = struct {
    success: u32 = 0,
    dlcs: []const types.Dlc = &.{},
};

/// Fetch `app_id`'s DLCs from the curated GitHub entitlements list. Owned by `gpa`.
pub fn fetchDlcsFromGithub(gpa: std.mem.Allocator, app_id: types.AppId) Error![]types.ResolvedDlc {
    const body = http.get(gpa, github_url) catch return error.FetchFailed;
    defer gpa.free(body);
    return decodeGithub(gpa, body, app_id);
}

/// Fetch `app_id`'s DLCs from the Steam store ajax endpoint. Owned by `gpa`.
pub fn fetchDlcsFromSteam(gpa: std.mem.Allocator, app_id: types.AppId) Error![]types.ResolvedDlc {
    var url_buf: [96]u8 = undefined;
    const url = std.mem.print(&url_buf, "https://store.steampowered.com/dlc/{d}/ajaxgetdlclist", .{app_id}) catch
        return error.FetchFailed;
    const body = http.get(gpa, url) catch return error.FetchFailed;
    defer gpa.free(body);
    return decodeSteam(gpa, body);
}

/// Parse the curated app→DLC map and project it down to `app_id`'s DLCs (names duped into
/// `gpa`). The pure half of `fetchDlcsFromGithub`.
pub fn decodeGithub(gpa: std.mem.Allocator, body: []const u8, app_id: types.AppId) Error![]types.ResolvedDlc {
    const parsed = http.decode(types.AppDlcNameMap, gpa, body) catch return error.BadResponse;
    defer parsed.deinit();

    const projected = types.dlcsFromApps(gpa, parsed.value, app_id) catch return error.OutOfMemory;
    defer gpa.free(projected);
    return ownedCopy(gpa, projected);
}

/// Parse the Steam ajax response, requiring `success == 1`, into a DLC list (names duped
/// into `gpa`). The pure half of `fetchDlcsFromSteam`.
pub fn decodeSteam(gpa: std.mem.Allocator, body: []const u8) Error![]types.ResolvedDlc {
    const parsed = http.decode(SteamResponse, gpa, body) catch return error.BadResponse;
    defer parsed.deinit();
    if (parsed.value.success != 1) return error.BadResponse;

    var out: std.ArrayList(types.ResolvedDlc) = .empty;
    errdefer freeOwned(gpa, out.items);
    for (parsed.value.dlcs) |dlc| {
        const id = dlc.id() catch continue; // skip entries whose appid isn't a number
        try out.append(gpa, .{ .id = id, .name = try gpa.dupe(u8, dlc.name) });
    }
    return out.toOwnedSlice(gpa);
}

/// Copy `dlcs` into a fresh slice owning duped names — so the result outlives the `Parsed`
/// the borrowed names came from.
fn ownedCopy(gpa: std.mem.Allocator, dlcs: []const types.ResolvedDlc) Error![]types.ResolvedDlc {
    const out = try gpa.alloc(types.ResolvedDlc, dlcs.len);
    errdefer gpa.free(out);
    var filled: usize = 0;
    errdefer for (out[0..filled]) |d| gpa.free(d.name);
    for (dlcs, 0..) |dlc, i| {
        out[i] = .{ .id = dlc.id, .name = try gpa.dupe(u8, dlc.name) };
        filled = i + 1;
    }
    return out;
}

/// Free a `ResolvedDlc` slice and the names it owns (the inverse of `ownedCopy`).
pub fn freeOwned(gpa: std.mem.Allocator, dlcs: []types.ResolvedDlc) void {
    for (dlcs) |d| gpa.free(d.name);
    gpa.free(dlcs);
}

// ─── tests ──────────────────────────────────────────────────────────────────

test "decodeGithub projects the app's DLCs and owns its names" {
    const body =
        \\{ "480": { "dlcs": { "1": "DLC One", "2": "DLC Two" } },
        \\  "70":  { "dlcs": { "7": "Other" } } }
    ;
    const dlcs = try decodeGithub(std.testing.allocator, body, 480);
    defer freeOwned(std.testing.allocator, dlcs);
    try std.testing.expectEqual(@as(usize, 2), dlcs.len);
    try std.testing.expectEqual(@as(types.AppId, 1), dlcs[0].id);
    try std.testing.expectEqualStrings("DLC Two", dlcs[1].name);
}

test "decodeGithub yields an empty list for an absent app" {
    const dlcs = try decodeGithub(std.testing.allocator, "{ \"70\": { \"dlcs\": {} } }", 480);
    defer freeOwned(std.testing.allocator, dlcs);
    try std.testing.expectEqual(@as(usize, 0), dlcs.len);
}

test "decodeSteam requires success==1 and converts string appids" {
    const body =
        \\{ "success": 1, "dlcs": [ { "appid": "11", "name": "Eleven" }, { "appid": "22", "name": "TwentyTwo" } ] }
    ;
    const dlcs = try decodeSteam(std.testing.allocator, body);
    defer freeOwned(std.testing.allocator, dlcs);
    try std.testing.expectEqual(@as(usize, 2), dlcs.len);
    try std.testing.expectEqual(@as(types.AppId, 22), dlcs[1].id);
    try std.testing.expectEqualStrings("Eleven", dlcs[0].name);
}

test "decodeSteam rejects a non-success response" {
    try std.testing.expectError(error.BadResponse, decodeSteam(std.testing.allocator,
        \\{ "success": 0, "dlcs": [] }
    ));
}

test "decodeSteam skips entries with a non-numeric appid" {
    const body =
        \\{ "success": 1, "dlcs": [ { "appid": "abc", "name": "Bad" }, { "appid": "5", "name": "Good" } ] }
    ;
    const dlcs = try decodeSteam(std.testing.allocator, body);
    defer freeOwned(std.testing.allocator, dlcs);
    try std.testing.expectEqual(@as(usize, 1), dlcs.len);
    try std.testing.expectEqual(@as(types.AppId, 5), dlcs[0].id);
}
