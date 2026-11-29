//! ISteamApps DLC logic: the unlock decision, the DLC count, and per-index DLC data. Steam
//! lists only the DLC the user owns and some unowned ones, so when smoke can unlock DLC it
//! serves a merged list: Steam's own entries, then the DLC from local config, the GitHub list,
//! the Steam store list, and the disk cache, which are gathered once per app.

const std = @import("std");
const pouch = @import("pouch");
const logger = pouch.logger;

const api = @import("api.zig");
const cache = @import("cache.zig");
const config = @import("config.zig");
const runtime = @import("runtime.zig");
const t = @import("types.zig");

/// The disk cache is keyed by this single top-level name.
const cache_key = "apps";

const io = std.Options.debug_io;

var mutex: std.Io.Mutex = .init;
/// Per app, the DLC from config, the remote lists, and the cache.
var app_dlc_map: std.AutoHashMapUnmanaged(t.AppId, []const t.ResolvedDlc) = .{};
/// Per app, the state of each remote list. A list that arrived, or that the server answered
/// with something unusable, is not fetched again.
var fetch_states: std.AutoHashMapUnmanaged(t.AppId, FetchState) = .{};
const FetchState = struct {
    github: SourceState = .pending,
    steam: SourceState = .pending,
    /// When a list last failed to arrive. Another try waits `retry_interval_ms` after it,
    /// because a game can ask for its DLC count many times a second.
    failed_at_ms: ?i64 = null,

    fn settled(state: FetchState) bool {
        return state.github != .pending and state.steam != .pending;
    }
};
const SourceState = union(enum) { pending, done: []const t.ResolvedDlc, unusable };
const retry_interval_ms = 60 * std.time.ms_per_s;
/// Per app, the list that `GetDLCCount` and `BGetDLCDataByIndex` serve, and the Steam count it
/// was built from. Steam fills its list in during the first moments of a session, so a new
/// count rebuilds it.
var served_map: std.AutoHashMapUnmanaged(t.AppId, Served) = .{};
/// `from_steam` counts the entries at the start of `list` that Steam listed itself.
const Served = struct { steam_count: c_int, list: []const t.ResolvedDlc, from_steam: usize };

const FetchFn = *const fn (std.mem.Allocator, t.AppId) api.Error![]t.ResolvedDlc;

/// What the aggregation reads from and writes to. Unit tests replace these, so that they
/// reach neither the network nor the real cache directory.
const Sources = struct {
    allocator: *const fn () std.mem.Allocator = runtime.allocator,
    github: FetchFn = api.fetchDlcsFromGithub,
    steam: FetchFn = api.fetchDlcsFromSteam,
    cached: *const fn (std.mem.Allocator, t.AppId) []const t.ResolvedDlc = cachedDlcs,
    save: *const fn (std.mem.Allocator, t.AppId, []const t.ResolvedDlc) void = saveDlcs,
    now_ms: *const fn () i64 = nowMs,
};

fn nowMs() i64 {
    return std.Io.Timestamp.now(io, .awake).toMilliseconds();
}
var sources: Sources = .{};
/// Whether `dlc_id` of `app_id` should report as unlocked, deferring to `original_result`
/// for the `original`/`undefined` statuses (the unlock precedence lives in `config`).
pub fn isDlcUnlocked(function_name: []const u8, app_id: t.AppId, dlc_id: t.AppId, original_result: bool) bool {
    const unlocked = config.isDlcUnlocked(app_id, dlc_id, original_result);
    // Both values, because only the pair shows whether smoke changed the answer: reporting
    // `unlocked: true` for a DLC Steam already grants proves nothing.
    logger.info("{s} -> app {d}, dlc {d}, steam: {}, reported: {}", .{
        .src = @src(),
        .args = .{ function_name, app_id, dlc_id, original_result, unlocked },
    });
    return unlocked;
}

/// The DLC count to report. Steam's count covers only the DLC the user owns and at most 64
/// unowned ones, so a game that walks the list misses the rest. When the config can unlock DLC
/// of the app, the count is that of the merged list; otherwise it is Steam's.
pub fn getDlcCount(app_id: t.AppId, original_count: c_int, original: DlcDataOriginal) c_int {
    const count = if (config.mayUnlockDlc(app_id))
        std.math.cast(c_int, servedList(app_id, original_count, original).len) orelse original_count
    else
        original_count;
    // Logged even when the original passes straight through: this is the call that tells a
    // reader whether the game asks Steam for its DLC list at all.
    logger.info("GetDLCCount -> app {d}, original {d}, reported {d}", .{
        .src = @src(),
        .args = .{ app_id, original_count, count },
    });
    return count;
}

/// The served DLC at `index` for `app_id`, or null if smoke serves no list for the app or the
/// index is out of range (in which case the caller falls back to the original).
pub fn dlcAt(app_id: t.AppId, index: c_int) ?t.ResolvedDlc {
    return (servedAt(app_id, index) orelse return null).dlc;
}

/// An entry of the served list, and whether Steam listed it itself.
pub const ServedDlc = struct { dlc: t.ResolvedDlc, from_steam: bool };

/// The served entry at `index`.
fn servedAt(app_id: t.AppId, index: c_int) ?ServedDlc {
    if (index < 0) return null;
    mutex.lockUncancelable(io);
    defer mutex.unlock(io);
    const served = served_map.get(app_id) orelse return null;
    const i: usize = @intCast(index);
    if (i >= served.list.len) return null;
    return .{ .dlc = served.list[i], .from_steam = i < served.from_steam };
}

/// Steam's own answers that `getDlcDataByIndex` builds on. `context` is passed back to each
/// function unchanged; a hook passes the interface instance.
pub const DlcDataOriginal = struct {
    context: *anyopaque,
    /// Steam's `BGetDLCDataByIndex` for the same arguments.
    get_data: *const fn (context: *anyopaque, index: c_int, p_dlc_id: *t.AppId, p_available: *bool, p_name: [*c]u8, name_buf_size: c_int) bool,
    /// Steam's ownership answer for one DLC, for an entry that Steam did not supply.
    is_subscribed: *const fn (context: *anyopaque, dlc_id: t.AppId) bool,
};

/// `BGetDLCDataByIndex`: serve the DLC at `index` from smoke's list when it serves one for the
/// app, else Steam's entry with the unlock decision as its availability. Returns whether the
/// outputs were written.
pub fn getDlcDataByIndex(
    app_id: t.AppId,
    index: c_int,
    p_dlc_id: *t.AppId,
    p_available: *bool,
    p_name: [*c]u8,
    name_buf_size: c_int,
    original: DlcDataOriginal,
) bool {
    if (servedAt(app_id, index)) |entry| {
        const original_unlocked = original.is_subscribed(original.context, entry.dlc.id);
        writeDlcData(app_id, entry, original_unlocked, p_dlc_id, p_available, p_name, name_buf_size);
        return true;
    }
    const ok = original.get_data(original.context, index, p_dlc_id, p_available, p_name, name_buf_size);
    if (ok) p_available.* = isDlcUnlocked("BGetDLCDataByIndex", app_id, p_dlc_id.*, p_available.*);
    return ok;
}

/// Fill a `BGetDLCDataByIndex` result from an aggregated DLC: its id, the unlock decision as
/// its availability (`original_unlocked` is Steam's answer for it), and its name. The log
/// marks a DLC that Steam did not list as injected.
pub fn writeDlcData(
    app_id: t.AppId,
    entry: ServedDlc,
    original_unlocked: bool,
    p_dlc_id: *t.AppId,
    p_available: *bool,
    p_name: [*c]u8,
    name_buf_size: c_int,
) void {
    p_dlc_id.* = entry.dlc.id;
    const function_name = if (entry.from_steam) "BGetDLCDataByIndex" else "BGetDLCDataByIndex(injected)";
    p_available.* = isDlcUnlocked(function_name, app_id, entry.dlc.id, original_unlocked);
    writeDlcName(p_name, name_buf_size, entry.dlc.name);
}

/// Copy `name` into the game's `dest` buffer, truncated to fit and always NUL-terminated.
pub fn writeDlcName(dest: [*c]u8, dest_size: c_int, name: []const u8) void {
    if (dest_size <= 0) return;
    const cap: usize = @intCast(dest_size);
    const n = @min(cap - 1, name.len);
    if (n > 0) @memcpy(dest[0..n], name[0..n]);
    dest[n] = 0;
}

/// The list to serve for `app_id`: Steam's `steam_count` entries first, so that their indexes
/// do not move, then the other DLC from `fetchAndCacheDlcs`, each id once.
fn servedList(app_id: t.AppId, steam_count: c_int, original: DlcDataOriginal) []const t.ResolvedDlc {
    const others = fetchAndCacheDlcs(app_id);

    mutex.lockUncancelable(io);
    defer mutex.unlock(io);
    if (served_map.get(app_id)) |served| {
        if (served.steam_count == steam_count) return served.list;
    }

    return buildServedList(app_id, steam_count, original, others) catch |e| {
        // An empty list makes each hook pass Steam's own entries through.
        logger.err("DLC list for app {d} not built, serving Steam's: {t}", .{ .src = @src(), .args = .{ app_id, e } });
        return &.{};
    };
}

fn buildServedList(
    app_id: t.AppId,
    steam_count: c_int,
    original: DlcDataOriginal,
    others: []const t.ResolvedDlc,
) std.mem.Allocator.Error![]const t.ResolvedDlc {
    const gpa = sources.allocator();
    var list: std.ArrayList(t.ResolvedDlc) = .empty;
    var seen: std.AutoHashMapUnmanaged(t.AppId, void) = .{};
    defer seen.deinit(gpa);
    var i: c_int = 0;
    while (i < steam_count) : (i += 1) {
        var id: t.AppId = 0;
        var available = false;
        var name: [256]u8 = undefined;
        if (!original.get_data(original.context, i, &id, &available, &name, name.len)) continue;
        if (try seen.fetchPut(gpa, id, {}) != null) continue;
        try list.append(gpa, .{ .id = id, .name = try gpa.dupe(u8, std.mem.sliceTo(&name, 0)) });
    }
    const from_steam = list.items.len;
    for (others) |dlc| {
        if (try seen.fetchPut(gpa, dlc.id, {}) != null) continue;
        try list.append(gpa, dlc);
    }

    const slice = try list.toOwnedSlice(gpa);
    try served_map.put(gpa, app_id, .{ .steam_count = steam_count, .list = slice, .from_steam = from_steam });
    return slice;
}

/// Aggregate `app_id`'s DLCs from local config, GitHub, Steam, and the disk cache into the
/// in-memory map and return them. A remote list that did not arrive is fetched again on a later
/// call, at most once per `retry_interval_ms`. All allocations are pinned in the
/// process-lifetime arena.
fn fetchAndCacheDlcs(app_id: t.AppId) []const t.ResolvedDlc {
    mutex.lockUncancelable(io);
    defer mutex.unlock(io);

    if (app_id == 0) return &.{};
    const gpa = sources.allocator();
    const entry = fetch_states.getOrPut(gpa, app_id) catch |e| return notMerged(app_id, e);
    if (!entry.found_existing) entry.value_ptr.* = .{};
    const state = entry.value_ptr;

    if (state.settled()) return app_dlc_map.get(app_id) orelse &.{};
    if (state.failed_at_ms) |failed_at| {
        if (sources.now_ms() - failed_at < retry_interval_ms) return app_dlc_map.get(app_id) orelse &.{};
    }

    return aggregateDlcs(gpa, app_id, state) catch |e| notMerged(app_id, e);
}

fn notMerged(app_id: t.AppId, err: std.mem.Allocator.Error) []const t.ResolvedDlc {
    logger.err("DLC sources for app {d} not merged: {t}", .{ .src = @src(), .args = .{ app_id, err } });
    return &.{};
}

fn aggregateDlcs(gpa: std.mem.Allocator, app_id: t.AppId, state: *FetchState) std.mem.Allocator.Error![]const t.ResolvedDlc {
    var failed = false;
    if (state.github == .pending) state.github = fetchSource(gpa, "GitHub", sources.github, app_id, &failed);
    if (state.steam == .pending) state.steam = fetchSource(gpa, "Steam store", sources.steam, app_id, &failed);
    state.failed_at_ms = if (failed) sources.now_ms() else null;

    var agg: std.ArrayList(t.ResolvedDlc) = .empty;
    for (config.extraDlcs(app_id)) |e| try agg.append(gpa, .{ .id = e.id, .name = e.name });
    if (state.github == .done) try agg.appendSlice(gpa, state.github.done);
    if (state.steam == .done) try agg.appendSlice(gpa, state.steam.done);

    if (state.github != .done or state.steam != .done) {
        const cached = sources.cached(gpa, app_id);
        logger.warn("app {d}: {d} DLC from the cache", .{ .src = @src(), .args = .{ app_id, cached.len } });
        try agg.appendSlice(gpa, cached);
    }

    const slice = try agg.toOwnedSlice(gpa);
    try app_dlc_map.put(gpa, app_id, slice);
    sources.save(gpa, app_id, slice);
    return slice;
}

/// Fetch one remote list. A server answer that is not a usable list is final, so the list is
/// not fetched again. A list that did not arrive sets `failed`, so that a later call tries again.
fn fetchSource(gpa: std.mem.Allocator, name: []const u8, fetch: FetchFn, app_id: t.AppId, failed: *bool) SourceState {
    const list = fetch(gpa, app_id) catch |e| {
        logger.warn("app {d}: the {s} DLC list failed: {t}", .{ .src = @src(), .args = .{ app_id, name, e } });
        if (e == error.BadResponse) return .unusable;
        failed.* = true;
        return .pending;
    };
    return .{ .done = list };
}

/// `app_id`'s DLCs from the disk cache, with names copied into `gpa`. Empty on a miss.
fn cachedDlcs(gpa: std.mem.Allocator, app_id: t.AppId) []const t.ResolvedDlc {
    const parsed = cache.get(t.AppDlcNameMap, gpa, cache_key) catch return &.{};
    defer parsed.deinit();
    const cached = t.dlcsFromApps(gpa, parsed.value, app_id) catch return &.{};
    const out = gpa.alloc(t.ResolvedDlc, cached.len) catch return &.{};
    for (cached, out) |dlc, *copy| copy.* = .{ .id = dlc.id, .name = gpa.dupe(u8, dlc.name) catch return &.{} };
    return out;
}

/// Merge `dlcs` into the on-disk app→DLC map under `app_id` and persist it, preserving
/// other apps' cached entries. Best-effort: a cache failure just means a re-fetch next run.
fn saveDlcs(gpa: std.mem.Allocator, app_id: t.AppId, dlcs: []const t.ResolvedDlc) void {
    var id_buf: [16]u8 = undefined;
    const key = std.mem.print(&id_buf, "{d}", .{app_id}) catch return;

    var apps: t.AppDlcNameMap = .{};
    if (cache.get(t.AppDlcNameMap, gpa, cache_key)) |parsed| {
        defer parsed.deinit();
        var it = parsed.value.map.iterator();
        while (it.next()) |kv| {
            if (std.mem.eql(u8, kv.key_ptr.*, key)) continue; // replaced below
            const app = dupApp(gpa, kv.value_ptr.*) catch continue;
            apps.map.put(gpa, gpa.dupe(u8, kv.key_ptr.*) catch continue, app) catch continue;
        }
    } else |_| {
        // No readable cache yet: the cache starts with this app alone.
    }

    const dlc_map = t.dlcMapFromList(gpa, dlcs) catch return;
    apps.map.put(gpa, gpa.dupe(u8, key) catch return, .{ .dlcs = dlc_map }) catch return;
    cache.put(gpa, cache_key, apps) catch |e| {
        logger.warn("DLC cache not saved: {t}", .{ .src = @src(), .args = .{e} });
    };
}

/// Deep-copy an `App`'s inner DLC map into `gpa` so it survives the source `Parsed` being
/// freed.
fn dupApp(gpa: std.mem.Allocator, app: t.App) !t.App {
    var dlcs: t.DlcNameMap = .{};
    var it = app.dlcs.map.iterator();
    while (it.next()) |kv| {
        try dlcs.map.put(gpa, try gpa.dupe(u8, kv.key_ptr.*), try gpa.dupe(u8, kv.value_ptr.*));
    }
    return .{ .dlcs = dlcs };
}

// ─── tests ──────────────────────────────────────────────────────────────────

test "writeDlcName: truncates to the buffer and always NUL-terminates" {
    var buf: [8]u8 = undefined;

    writeDlcName(&buf, buf.len, "Hi");
    try std.testing.expectEqualStrings("Hi", std.mem.sliceTo(&buf, 0));

    // A name longer than the buffer is truncated to size-1 plus the terminator.
    writeDlcName(&buf, buf.len, "TooLongName");
    try std.testing.expectEqualStrings("TooLong", std.mem.sliceTo(&buf, 0));
    try std.testing.expectEqual(@as(u8, 0), buf[7]);

    // A non-positive buffer size writes nothing.
    var untouched: [1]u8 = .{0xAA};
    writeDlcName(&untouched, 0, "x");
    try std.testing.expectEqual(@as(u8, 0xAA), untouched[0]);
}

/// Test doubles for `sources`: fixed answers and call counts, with one arena for everything
/// the aggregation allocates.
const Fake = struct {
    var arena: std.heap.ArenaAllocator = undefined;
    var github_calls: u32 = 0;
    var steam_calls: u32 = 0;
    var saved: ?[]const t.ResolvedDlc = null;
    var github_fails = false;
    var steam_fails = false;
    /// The error of a failed fetch.
    var fail_error: api.Error = error.FetchFailed;
    var now: i64 = 0;

    const github_list = [_]t.ResolvedDlc{ .{ .id = 20, .name = "GitHub" }, .{ .id = 21, .name = "GitHub 2" } };
    const steam_list = [_]t.ResolvedDlc{.{ .id = 30, .name = "Steam" }};
    const cached_list = [_]t.ResolvedDlc{.{ .id = 40, .name = "Cached" }};

    fn install(github_fails_: bool, steam_fails_: bool) void {
        arena = .init(std.testing.allocator);
        github_calls = 0;
        steam_calls = 0;
        saved = null;
        github_fails = github_fails_;
        steam_fails = steam_fails_;
        fail_error = error.FetchFailed;
        now = 0;
        app_dlc_map = .{};
        fetch_states = .{};
        served_map = .{};
        sources = .{ .allocator = allocator, .github = github, .steam = steam, .cached = cached, .save = save, .now_ms = clock };
    }

    fn uninstall() void {
        app_dlc_map = .{};
        fetch_states = .{};
        served_map = .{};
        sources = .{};
        config.get().* = .{};
        arena.deinit();
    }

    fn allocator() std.mem.Allocator {
        return arena.allocator();
    }
    fn github(gpa: std.mem.Allocator, _: t.AppId) api.Error![]t.ResolvedDlc {
        github_calls += 1;
        if (github_fails) return fail_error;
        return gpa.dupe(t.ResolvedDlc, &github_list);
    }
    fn steam(gpa: std.mem.Allocator, _: t.AppId) api.Error![]t.ResolvedDlc {
        steam_calls += 1;
        if (steam_fails) return fail_error;
        return gpa.dupe(t.ResolvedDlc, &steam_list);
    }
    fn clock() i64 {
        return now;
    }
    fn cached(_: std.mem.Allocator, _: t.AppId) []const t.ResolvedDlc {
        return &cached_list;
    }
    fn save(_: std.mem.Allocator, _: t.AppId, list: []const t.ResolvedDlc) void {
        saved = list;
    }

    fn ids(list: []const t.ResolvedDlc) ![]t.AppId {
        const out = try arena.allocator().alloc(t.AppId, list.len);
        for (list, out) |d, *id| id.* = d.id;
        return out;
    }

    /// Steam's own list: 30, which the store list repeats, and 99, which only Steam has.
    const steam_own = [_]t.ResolvedDlc{ .{ .id = 30, .name = "Steam owned" }, .{ .id = 99, .name = "Unlisted" } };
    var steam_reads: u32 = 0;
    fn getData(_: *anyopaque, index: c_int, p_dlc_id: *t.AppId, p_available: *bool, p_name: [*c]u8, size: c_int) bool {
        steam_reads += 1;
        if (index < 0 or index >= steam_own.len) return false;
        const dlc = steam_own[@intCast(index)];
        p_dlc_id.* = dlc.id;
        p_available.* = true;
        writeDlcName(p_name, size, dlc.name);
        return true;
    }
    fn isSubscribed(_: *anyopaque, _: t.AppId) bool {
        return false;
    }
    var context: u8 = 0;
    fn original() DlcDataOriginal {
        return .{ .context = &context, .get_data = getData, .is_subscribed = isSubscribed };
    }
};

test "aggregation merges config, GitHub, and Steam in that order and saves the result" {
    Fake.install(false, false);
    defer Fake.uninstall();
    config.get().* = .{ .extra_dlcs = &.{.{ .app_id = 480, .dlcs = &.{.{ .id = 10, .name = "Config" }} }} };

    const list = fetchAndCacheDlcs(480);
    try std.testing.expectEqualSlices(t.AppId, &.{ 10, 20, 21, 30 }, try Fake.ids(list));
    try std.testing.expectEqualStrings("GitHub 2", list[2].name);
    try std.testing.expectEqual(list.ptr, Fake.saved.?.ptr);
}

test "a full fetch is remembered, so a second call does not fetch again" {
    Fake.install(false, false);
    defer Fake.uninstall();

    _ = fetchAndCacheDlcs(480);
    const second = fetchAndCacheDlcs(480);
    try std.testing.expectEqual(@as(u32, 1), Fake.github_calls);
    try std.testing.expectEqual(@as(u32, 1), Fake.steam_calls);
    try std.testing.expectEqualSlices(t.AppId, &.{ 20, 21, 30 }, try Fake.ids(second));
}

test "a list that did not arrive falls back to the cache and is fetched again after the wait" {
    Fake.install(false, true);
    defer Fake.uninstall();

    const first = fetchAndCacheDlcs(480);
    try std.testing.expectEqualSlices(t.AppId, &.{ 20, 21, 40 }, try Fake.ids(first));

    // Before the wait ends, a call serves the same list and fetches nothing.
    Fake.steam_fails = false;
    Fake.now = retry_interval_ms - 1;
    try std.testing.expectEqual(first.ptr, fetchAndCacheDlcs(480).ptr);
    try std.testing.expectEqual(@as(u32, 1), Fake.steam_calls);

    // After it, only the list that failed is fetched again.
    Fake.now = retry_interval_ms;
    const second = fetchAndCacheDlcs(480);
    try std.testing.expectEqual(@as(u32, 2), Fake.steam_calls);
    try std.testing.expectEqual(@as(u32, 1), Fake.github_calls);
    try std.testing.expectEqualSlices(t.AppId, &.{ 20, 21, 30 }, try Fake.ids(second));

    // Both lists arrived, so no later call fetches.
    Fake.now = 10 * retry_interval_ms;
    _ = fetchAndCacheDlcs(480);
    try std.testing.expectEqual(@as(u32, 2), Fake.steam_calls);
}

test "an unusable answer is final: the list is not fetched again, and the cache serves" {
    Fake.install(false, true);
    defer Fake.uninstall();
    Fake.fail_error = error.BadResponse;

    try std.testing.expectEqualSlices(t.AppId, &.{ 20, 21, 40 }, try Fake.ids(fetchAndCacheDlcs(480)));
    Fake.now = 10 * retry_interval_ms;
    try std.testing.expectEqualSlices(t.AppId, &.{ 20, 21, 40 }, try Fake.ids(fetchAndCacheDlcs(480)));
    try std.testing.expectEqual(@as(u32, 1), Fake.steam_calls);
    try std.testing.expectEqual(@as(u32, 1), Fake.github_calls);
}

test "both fetches failing serves the config and cached DLC" {
    Fake.install(true, true);
    defer Fake.uninstall();
    config.get().* = .{ .extra_dlcs = &.{.{ .app_id = 480, .dlcs = &.{.{ .id = 10, .name = "Config" }} }} };

    try std.testing.expectEqualSlices(t.AppId, &.{ 10, 40 }, try Fake.ids(fetchAndCacheDlcs(480)));
}

test "AppID 0 aggregates nothing and fetches nothing" {
    Fake.install(false, false);
    defer Fake.uninstall();

    try std.testing.expectEqual(@as(usize, 0), fetchAndCacheDlcs(0).len);
    try std.testing.expectEqual(@as(u32, 0), Fake.github_calls + Fake.steam_calls);
}

test "getDlcCount serves Steam's entries first, then the other sources, each DLC once" {
    Fake.install(false, false);
    defer Fake.uninstall();

    // Steam lists 2, far under 64, and the merge still runs.
    try std.testing.expectEqual(@as(c_int, 4), getDlcCount(480, 2, Fake.original()));
    try std.testing.expectEqualSlices(t.AppId, &.{ 30, 99, 20, 21 }, try Fake.ids(served_map.get(480).?.list));
    try std.testing.expectEqualStrings("Unlisted", dlcAt(480, 1).?.name);
}

test "getDlcCount rebuilds the list only when Steam's count changes" {
    Fake.install(false, false);
    defer Fake.uninstall();

    // Early in a session Steam has loaded no DLC data yet.
    try std.testing.expectEqual(@as(c_int, 3), getDlcCount(480, 0, Fake.original()));
    const reads = Fake.steam_reads;
    try std.testing.expectEqual(@as(c_int, 3), getDlcCount(480, 0, Fake.original()));
    try std.testing.expectEqual(reads, Fake.steam_reads);
    try std.testing.expectEqual(@as(c_int, 4), getDlcCount(480, 2, Fake.original()));
}

test "getDlcCount passes Steam's count through when the config cannot unlock DLC" {
    Fake.install(false, false);
    defer Fake.uninstall();
    config.get().* = .{ .default_app_status = .original };

    try std.testing.expectEqual(@as(c_int, 2), getDlcCount(480, 2, Fake.original()));
    try std.testing.expectEqual(@as(u32, 0), Fake.github_calls + Fake.steam_calls);
    try std.testing.expectEqual(@as(?t.ResolvedDlc, null), dlcAt(480, 0));
}

test "the served list marks the entries that Steam listed itself" {
    Fake.install(false, false);
    defer Fake.uninstall();
    // Steam lists 30 and 99; the other sources add 20 and 21.
    _ = getDlcCount(480, 2, Fake.original());

    try std.testing.expect(servedAt(480, 0).?.from_steam);
    try std.testing.expect(servedAt(480, 1).?.from_steam);
    try std.testing.expect(!servedAt(480, 2).?.from_steam);
    try std.testing.expect(!servedAt(480, 3).?.from_steam);
}

test "dlcAt serves the served list and rejects out-of-range indexes and unknown apps" {
    Fake.install(false, false);
    defer Fake.uninstall();
    _ = getDlcCount(480, 0, Fake.original());

    try std.testing.expectEqual(@as(t.AppId, 20), dlcAt(480, 0).?.id);
    try std.testing.expectEqual(@as(t.AppId, 30), dlcAt(480, 2).?.id);
    try std.testing.expectEqual(@as(?t.ResolvedDlc, null), dlcAt(480, 3));
    try std.testing.expectEqual(@as(?t.ResolvedDlc, null), dlcAt(480, -1));
    try std.testing.expectEqual(@as(?t.ResolvedDlc, null), dlcAt(999, 0));
}

test "writeDlcData fills the id, the unlock decision, and a truncated name" {
    defer config.get().* = .{};
    var id: t.AppId = 0;
    var available = true;
    var name: [5]u8 = undefined;
    const dlc: t.ResolvedDlc = .{ .id = 7, .name = "Season Pass" };

    config.get().* = .{ .default_app_status = .locked };
    writeDlcData(480, .{ .dlc = dlc, .from_steam = false }, true, &id, &available, &name, name.len);
    try std.testing.expectEqual(@as(t.AppId, 7), id);
    try std.testing.expect(!available);
    try std.testing.expectEqualStrings("Seas", std.mem.sliceTo(&name, 0));

    config.get().* = .{ .default_app_status = .original };
    writeDlcData(480, .{ .dlc = dlc, .from_steam = false }, true, &id, &available, &name, name.len);
    try std.testing.expect(available); // `.original` keeps Steam's answer
}

test "getDlcDataByIndex passes Steam's entry through with the unlock decision as availability" {
    Fake.install(false, false);
    defer Fake.uninstall();
    config.get().* = .{ .default_app_status = .locked };

    const Steam = struct {
        fn getData(_: *anyopaque, index: c_int, p_dlc_id: *t.AppId, p_available: *bool, p_name: [*c]u8, size: c_int) bool {
            if (index != 0) return false;
            p_dlc_id.* = 555;
            p_available.* = true;
            writeDlcName(p_name, size, "Steam DLC");
            return true;
        }
        fn isSubscribed(_: *anyopaque, _: t.AppId) bool {
            return true;
        }
    };
    var context: u8 = 0;
    const original: DlcDataOriginal = .{ .context = &context, .get_data = Steam.getData, .is_subscribed = Steam.isSubscribed };

    var id: t.AppId = 0;
    var available = true;
    var name: [16]u8 = undefined;
    try std.testing.expect(getDlcDataByIndex(480, 0, &id, &available, &name, name.len, original));
    try std.testing.expectEqual(@as(t.AppId, 555), id);
    try std.testing.expect(!available); // `.locked` overrides Steam's `true`
    try std.testing.expect(!getDlcDataByIndex(480, 1, &id, &available, &name, name.len, original));

    // With a served list, the entry comes from it, not from Steam.
    config.get().* = .{ .default_app_status = .unlocked };
    _ = getDlcCount(480, 0, original);
    try std.testing.expect(getDlcDataByIndex(480, 2, &id, &available, &name, name.len, original));
    try std.testing.expectEqual(@as(t.AppId, 30), id);
    try std.testing.expectEqualStrings("Steam", std.mem.sliceTo(&name, 0));
}
