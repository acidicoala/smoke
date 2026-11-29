//! ISteamInventory item injection: `GetResultItems` is called twice — first with a null
//! array to learn the count, then with a buffer to fill. smoke inflates the count by the
//! auto-injected (fetched from Steam) and config-injected item definitions, and writes the
//! synthetic items past the originals on the fill pass.

const std = @import("std");

const pouch = @import("pouch");
const logger = pouch.logger;

const config = @import("config.zig");
const runtime = @import("runtime.zig");
const t = @import("types.zig");

const io = std.Options.debug_io;

/// Guards the two-phase count/fill sequence and the auto-item fetch.
var mutex: std.Io.Mutex = .init;

var saved_original_count: u32 = 0;
var auto_items: ?[]const t.SteamItemDef = null;

/// Acquire the inventory lock for the duration of a count/fill pass.
pub fn lock() void {
    mutex.lockUncancelable(io);
}

pub fn unlock() void {
    mutex.unlock(io);
}

/// Remember how many items the original reported on the null (count) pass, so the fill pass
/// knows where smoke's injected items begin.
pub fn rememberOriginalCount(n: u32) void {
    saved_original_count = n;
}

pub fn originalCount() u32 {
    return saved_original_count;
}

/// Whether the auto-injected item set still needs a fetch from Steam.
pub fn needAutoFetch() bool {
    return auto_items == null;
}

/// Record the auto-injected item definitions fetched from Steam. Steam loads definitions
/// after the session starts, so an empty fetch is not kept: the next count pass fetches again.
pub fn storeAutoItems(items: []const t.SteamItemDef) void {
    if (items.len != 0) auto_items = items;
}

pub fn autoItems() []const t.SteamItemDef {
    return auto_items orelse &.{};
}

/// The inflated item count: the original plus the auto- and config-injected items.
pub fn injectedTotal(original: u32, auto_count: usize, injected_count: usize) u32 {
    return original +% @as(u32, @intCast(auto_count)) +% @as(u32, @intCast(injected_count));
}

/// A synthetic inventory item: definition == item id, a single unit, no flags.
pub fn newItem(id: t.SteamItemDef) t.SteamItemDetails {
    return .{ .item_id = id, .definition = id, .quantity = 1, .flags = 0 };
}

/// Write a synthetic item per id of `auto`, then of `extra`, into `out` from index `base`,
/// stopping at `capacity`, the size of the game's buffer. Returns the item count to report.
/// The game sized the buffer on its count pass, so items that arrive after it do not fit.
pub fn writeInjectedItems(
    out: [*c]t.SteamItemDetails,
    capacity: u32,
    base: u32,
    auto: []const t.SteamItemDef,
    extra: []const t.SteamItemDef,
) u32 {
    var n = @min(base, capacity);
    for ([_][]const t.SteamItemDef{ auto, extra }) |ids| {
        for (ids) |id| {
            if (n == capacity) return n;
            out[n] = newItem(id);
            n += 1;
        }
    }
    return n;
}

/// Steam's `GetItemDefinitionIDs`, which the auto-injection reads. `context` is passed back
/// unchanged; a hook passes the interface instance.
pub const DefinitionIds = struct {
    context: *anyopaque,
    get: *const fn (context: *anyopaque, ids: ?[*]t.SteamItemDef, count: *u32) bool,
};

/// `GetResultItems`, after Steam's own call succeeded. `items` is null on the count pass: the
/// count then grows by the injected items. On the fill pass, the injected items follow the
/// real ones, within `capacity`, the size the game passed in before Steam overwrote `count`.
pub fn getResultItems(items: ?[*]t.SteamItemDetails, count: *u32, capacity: u32, definitions: DefinitionIds) void {
    lock();
    defer unlock();

    const cfg = config.get();
    // Only a count pass fetches: the game sizes its buffer from that pass, so the auto items
    // must not change between it and the fill pass.
    if (items == null and cfg.auto_inject_inventory and needAutoFetch()) {
        storeAutoItems(fetchDefinitionIds(definitions) orelse &.{});
    }

    const auto: []const t.SteamItemDef = if (cfg.auto_inject_inventory) autoItems() else &.{};
    const extra = cfg.extra_inventory_items;

    if (items) |out| {
        count.* = writeInjectedItems(out, capacity, originalCount(), auto, extra);
    } else {
        rememberOriginalCount(count.*);
        if (auto.len != 0 or extra.len != 0) {
            logger.info("inventory: injecting {d} items ({d} auto, {d} config) beside {d} owned", .{
                .src = @src(),
                .args = .{ auto.len + extra.len, auto.len, extra.len, count.* },
            });
        }
        count.* = injectedTotal(count.*, auto.len, extra.len);
    }
}

/// `CheckResultSteamID`: every result belongs to the expected Steam ID, so injected and
/// family-shared items clear the game's ownership check, which Steam would fail.
pub fn checkResultSteamId() bool {
    return true;
}

/// Every item definition ID, read through a count call and a fill call. Null if either fails.
fn fetchDefinitionIds(definitions: DefinitionIds) ?[]const t.SteamItemDef {
    var count: u32 = 0;
    if (!definitions.get(definitions.context, null, &count)) return null;
    if (count == 0) return &.{};

    const ids = runtime.allocator().alloc(t.SteamItemDef, count) catch return null;
    if (!definitions.get(definitions.context, ids.ptr, &count)) return null;
    return ids[0..count];
}

// ─── tests ──────────────────────────────────────────────────────────────────

test "newItem mirrors the definition id into a single-unit item" {
    const item = newItem(777);
    try std.testing.expectEqual(@as(t.SteamItemInstanceId, 777), item.item_id);
    try std.testing.expectEqual(@as(u32, 777), item.definition);
    try std.testing.expectEqual(@as(u16, 1), item.quantity);
    try std.testing.expectEqual(@as(u16, 0), item.flags);
}

test "injectedTotal sums originals with both injected sets" {
    try std.testing.expectEqual(@as(u32, 5), injectedTotal(2, 1, 2));
    try std.testing.expectEqual(@as(u32, 3), injectedTotal(3, 0, 0));
}

test "writeInjectedItems fills past the originals, auto items first" {
    var buf: [5]t.SteamItemDetails = undefined;
    const n = writeInjectedItems(&buf, buf.len, 2, &.{100}, &.{ 200, 300 });

    try std.testing.expectEqual(@as(u32, 5), n);
    try std.testing.expectEqual(@as(u32, 100), buf[2].definition);
    try std.testing.expectEqual(@as(u32, 200), buf[3].definition);
    try std.testing.expectEqual(@as(t.SteamItemInstanceId, 300), buf[4].item_id);
}

test "writeInjectedItems stops at the buffer the game allocated" {
    var buf: [4]t.SteamItemDetails = undefined;
    buf[3] = newItem(1);
    // The count pass saw no auto items, so the game allocated 2 originals + 1 extra item.
    const n = writeInjectedItems(&buf, 3, 2, &.{ 100, 101 }, &.{200});

    try std.testing.expectEqual(@as(u32, 3), n);
    try std.testing.expectEqual(@as(u32, 100), buf[2].definition);
    try std.testing.expectEqual(@as(u32, 1), buf[3].definition); // untouched
    // An original count larger than the buffer reports only what fits.
    try std.testing.expectEqual(@as(u32, 3), writeInjectedItems(&buf, 3, 5, &.{}, &.{}));
}

test "an empty auto-item fetch is not kept, so a later count pass fetches again" {
    defer auto_items = null;
    auto_items = null;

    storeAutoItems(&.{});
    try std.testing.expect(needAutoFetch());

    storeAutoItems(&.{ 7, 8 });
    try std.testing.expect(!needAutoFetch());
    try std.testing.expectEqualSlices(t.SteamItemDef, &.{ 7, 8 }, autoItems());
}

test "getResultItems inflates the count, then appends within the game's buffer" {
    defer {
        auto_items = null;
        config.get().* = .{};
    }
    auto_items = null;
    config.get().* = .{ .auto_inject_inventory = true, .extra_inventory_items = &.{900} };

    const Steam = struct {
        fn get(_: *anyopaque, ids: ?[*]t.SteamItemDef, count: *u32) bool {
            const all = [_]t.SteamItemDef{ 100, 101 };
            if (ids) |out| @memcpy(out[0..all.len], &all);
            count.* = all.len;
            return true;
        }
    };
    var context: u8 = 0;
    const definitions: DefinitionIds = .{ .context = &context, .get = Steam.get };

    var count: u32 = 1; // Steam's own count pass found one item
    getResultItems(null, &count, 0, definitions);
    try std.testing.expectEqual(@as(u32, 4), count);

    var buf: [4]t.SteamItemDetails = undefined;
    buf[0] = newItem(7); // Steam's item
    count = 1;
    getResultItems(&buf, &count, buf.len, definitions);
    try std.testing.expectEqual(@as(u32, 4), count);
    try std.testing.expectEqual(@as(u32, 7), buf[0].definition);
    try std.testing.expectEqual(@as(u32, 100), buf[1].definition);
    try std.testing.expectEqual(@as(u32, 101), buf[2].definition);
    try std.testing.expectEqual(@as(u32, 900), buf[3].definition);
}
