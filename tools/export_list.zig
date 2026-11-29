//! Merges the exports of Steamworks SDK archives into the forwarded export list: every name
//! that `steam_api.dll`, `steam_api64.dll`, or the 32- or 64-bit `libsteam_api.so` of any
//! given SDK exports. Each game ships its own SDK version, so the list must cover them all.

const std = @import("std");
const Io = std.Io;

const elf = @import("elf.zig");
const pe = @import("pe.zig");
const sdk_archive = @import("sdk_archive.zig");

const usage = "usage: export-list <export list> <work directory> <steamworks_sdk.zip>...";

/// The libraries whose exports the proxy must cover, by their path inside an SDK archive.
/// The ARM builds are left out: smoke builds only for x86 and x86_64.
const library_suffixes = [_][]const u8{
    "redistributable_bin/steam_api.dll",
    "redistributable_bin/win64/steam_api64.dll",
    "redistributable_bin/linux32/libsteam_api.so",
    "redistributable_bin/linux64/libsteam_api.so",
};

const max_library_bytes = 64 * 1024 * 1024;

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const io = init.io;

    var stdout_buffer: [4 * 1024]u8 = undefined;
    var stdout_writer = Io.File.stdout().writer(io, &stdout_buffer);
    const out = &stdout_writer.interface;
    defer out.flush() catch {};

    const args = try std.process.Args.toSlice(init.minimal.args, arena);
    if (args.len < 4) return fail(out, "{s}\n", .{usage});
    const list_path = args[1];
    const work_path = args[2];

    var names: std.array_hash_map.String(void) = .empty;
    for (args[3..]) |zip_path| {
        const found = try addArchive(arena, io, &names, zip_path, work_path);
        try out.print("read     {s}: {d} libraries\n", .{ std.Io.Dir.path.basename(zip_path), found });
    }

    const cwd = Io.Dir.cwd();
    const existing = try cwd.readFileAlloc(io, list_path, arena, .limited(max_library_bytes));
    const merged = try merge(arena, existing, names.keys());
    try cwd.writeFile(io, .{ .sub_path = list_path, .data = merged.text });

    for (merged.added) |name| try out.print("added    {s}\n", .{name});
    try out.print("\n{d} name(s) added, {d} in the list\n", .{ merged.added.len, merged.count });
}

/// Add the export names of the libraries in one SDK archive to `names`. Returns how many
/// libraries the archive held.
fn addArchive(
    arena: std.mem.Allocator,
    io: Io,
    names: *std.array_hash_map.String(void),
    zip_path: []const u8,
    work_path: []const u8,
) !usize {
    const libraries = try sdk_archive.extract(arena, io, zip_path, work_path, isLibrary, max_library_bytes);
    for (libraries) |library| {
        for (try exportNames(arena, library.bytes)) |name| {
            if (keep(name)) try names.put(arena, name, {});
        }
    }
    return libraries.len;
}

/// Whether the archive entry at `path` is one of the libraries the proxy stands in for.
fn isLibrary(path: []const u8) bool {
    for (library_suffixes) |suffix| {
        if (std.mem.endsWith(u8, path, suffix)) return true;
    }
    return false;
}

/// Every name that an ELF or PE library exports.
fn exportNames(arena: std.mem.Allocator, bytes: []const u8) ![]const []const u8 {
    if (std.mem.startsWith(u8, bytes, "MZ")) return pe.exports(arena, bytes);

    var out: std.ArrayList([]const u8) = .empty;
    for (try elf.dynamicSymbols(arena, bytes)) |sym| {
        if (sym.defined) try out.append(arena, sym.name);
    }
    return out.toOwnedSlice(arena);
}

/// Whether an exported name belongs to the Steam API. Older Linux builds link the C++
/// runtime statically and export it too (`_ZN…`, `_ZTV…`), and every build exports linker
/// symbols (`_init`, `_fini`, `__wrap_…`). All of these, and no API name, start with `_`.
fn keep(name: []const u8) bool {
    return name.len != 0 and name[0] != '_';
}

const Merged = struct {
    /// The new list: one name per line, sorted.
    text: []const u8,
    /// The names that were not in the old list, sorted.
    added: []const []const u8,
    count: usize,
};

/// The sorted union of the names in `existing` (one per line) and `new_names`.
fn merge(arena: std.mem.Allocator, existing: []const u8, new_names: []const []const u8) !Merged {
    var all: std.array_hash_map.String(void) = .empty;
    var lines = std.mem.tokenizeAny(u8, existing, "\r\n");
    while (lines.next()) |line| {
        const name = std.mem.trim(u8, line, " \t");
        if (name.len != 0) try all.put(arena, name, {});
    }

    var added: std.ArrayList([]const u8) = .empty;
    for (new_names) |name| {
        if (all.contains(name)) continue;
        try all.put(arena, name, {});
        try added.append(arena, name);
    }

    const sorted = try arena.dupe([]const u8, all.keys());
    std.mem.sort([]const u8, sorted, {}, lessThan);
    std.mem.sort([]const u8, added.items, {}, lessThan);

    var text: std.ArrayList(u8) = .empty;
    for (sorted) |name| {
        try text.appendSlice(arena, name);
        try text.append(arena, '\n');
    }
    return .{ .text = text.items, .added = added.items, .count = sorted.len };
}

fn lessThan(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.order(u8, a, b) == .lt;
}

fn fail(out: *Io.Writer, comptime fmt: []const u8, args: anytype) noreturn {
    out.print(fmt, args) catch {};
    out.flush() catch {};
    std.process.exit(1);
}

// ─── tests ──────────────────────────────────────────────────────────────────

test "isLibrary picks the four x86 libraries and nothing else" {
    try std.testing.expect(isLibrary("sdk/redistributable_bin/steam_api.dll"));
    try std.testing.expect(isLibrary("sdk/redistributable_bin/win64/steam_api64.dll"));
    try std.testing.expect(isLibrary("sdk/redistributable_bin/linux32/libsteam_api.so"));
    try std.testing.expect(isLibrary("sdk/redistributable_bin/linux64/libsteam_api.so"));
    try std.testing.expect(!isLibrary("sdk/redistributable_bin/linuxarm64/libsteam_api.so"));
    try std.testing.expect(!isLibrary("sdk/redistributable_bin/steam_api.lib"));
    try std.testing.expect(!isLibrary("sdk/redistributable_bin/osx/libsteam_api.dylib"));
}

test "keep drops runtime and linker symbols and keeps every form of API name" {
    for ([_][]const u8{ "SteamAPI_Init", "g_pSteamClientGameServer", "GetHSteamUser", "ISteamApps_BIsSubscribedApp", "CLobbyCreated_t_SetCallResult", "VR_Init" }) |name| {
        try std.testing.expect(keep(name));
    }
    for ([_][]const u8{ "_init", "_fini", "__wrap_memcpy", "_ZTVSt9exception", "" }) |name| {
        try std.testing.expect(!keep(name));
    }
}

test "merge sorts the union and reports only the new names" {
    const arena_state = std.testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(arena_state);
    defer arena.deinit();

    const merged = try merge(arena.allocator(), "SteamB\r\nSteamA\n\n", &.{ "SteamC", "SteamA", "SteamAA" });
    try std.testing.expectEqualStrings("SteamA\nSteamAA\nSteamB\nSteamC\n", merged.text);
    try std.testing.expectEqual(@as(usize, 2), merged.added.len);
    try std.testing.expectEqualStrings("SteamAA", merged.added[0]);
    try std.testing.expectEqualStrings("SteamC", merged.added[1]);
    try std.testing.expectEqual(@as(usize, 4), merged.count);
}
