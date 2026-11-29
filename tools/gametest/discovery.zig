//! Find the Steam installation, its libraries, the installed games, and a game's Steamworks libraries.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;

const elf = @import("../elf.zig");
const files = @import("files.zig");
const pe = @import("../pe.zig");
const steam_lib = @import("../steam_lib.zig");
const vdf = @import("../vdf.zig");

const exists = files.exists;
const fail = files.fail;
const identifyFile = files.identifyFile;
const isDigits = files.isDigits;
const max_lib_bytes = files.max_lib_bytes;

pub const App = struct {
    id: []const u8,
    name: []const u8,
    install_dir: []const u8,
    library: []const u8,
};

/// A Steamworks library found in a game's install tree.
pub const Target = struct {
    /// Directory holding the library.
    dir: []const u8,
    /// Its filename, e.g. `libsteam_api.so`.
    name: []const u8,
    /// Full path.
    path: []const u8,
};

/// The first Steam data directory that holds a library index.
pub fn findSteamRoot(arena: std.mem.Allocator, io: Io, environ: std.process.Environ) !?[]const u8 {
    if (builtin.target.os.tag == .windows) {
        // Windows: Steam installs under Program Files; its libraryfolders.vdf names any other
        // library drives. Check the usual install roots for the one holding the library index.
        for ([_][]const u8{ "ProgramFiles(x86)", "ProgramW6432", "ProgramFiles" }) |var_name| {
            const program_files = environ.getAlloc(arena, var_name) catch continue;
            const root = try std.Io.Dir.path.join(arena, &.{ program_files, "Steam" });
            const index = try std.Io.Dir.path.join(arena, &.{ root, "steamapps", "libraryfolders.vdf" });
            if (exists(io, index)) return root;
        }
        return null;
    }
    const home = environ.getAlloc(arena, "HOME") catch return null;
    for ([_][]const u8{
        ".local/share/Steam",
        ".steam/steam",
        ".steam/root",
        ".var/app/com.valvesoftware.Steam/data/Steam",
    }) |rel| {
        const root = try std.Io.Dir.path.join(arena, &.{ home, rel });
        const index = try std.Io.Dir.path.join(arena, &.{ root, "steamapps", "libraryfolders.vdf" });
        if (exists(io, index)) return root;
    }
    return null;
}

/// Every library directory Steam knows about, the root itself included.
pub fn readLibraries(arena: std.mem.Allocator, io: Io, steam_root: []const u8) ![]const []const u8 {
    const index = try std.Io.Dir.path.join(arena, &.{ steam_root, "steamapps", "libraryfolders.vdf" });
    const text = try Io.Dir.cwd().readFileAlloc(io, index, arena, .limited(4 * 1024 * 1024));

    var list: std.ArrayList([]const u8) = .empty;
    try list.append(arena, steam_root);
    for (try vdf.values(arena, text, "path")) |p| {
        if (!std.mem.eql(u8, p, steam_root)) try list.append(arena, p);
    }
    return list.toOwnedSlice(arena);
}

/// Every installed app across `libraries`, read from its `appmanifest_*.acf`.
pub fn findApps(arena: std.mem.Allocator, io: Io, libraries: []const []const u8) ![]App {
    var apps: std.ArrayList(App) = .empty;

    for (libraries) |library| {
        const steamapps = try std.Io.Dir.path.join(arena, &.{ library, "steamapps" });
        var dir = Io.Dir.cwd().openDir(io, steamapps, .{ .iterate = true }) catch continue;
        defer dir.close(io);

        var it = dir.iterate();
        manifests: while (try it.next(io)) |entry| {
            if (entry.kind != .file) continue :manifests;
            if (!isAppManifest(entry.name)) continue :manifests;

            const path = try std.Io.Dir.path.join(arena, &.{ steamapps, entry.name });
            const text = Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(4 * 1024 * 1024)) catch continue :manifests;
            const install_dir = (try vdf.firstValue(arena, text, "installdir")) orelse continue :manifests;
            const id = (try vdf.firstValue(arena, text, "appid")) orelse continue :manifests;
            const name = (try vdf.firstValue(arena, text, "name")) orelse id;
            try apps.append(arena, .{ .id = id, .name = name, .install_dir = install_dir, .library = library });
        }
    }

    return dedupeApps(arena, io, try apps.toOwnedSlice(arena));
}

/// Steam names a manifest `appmanifest_<appid>.acf` exactly. Anything else sharing the
/// prefix is somebody's copy — `appmanifest_100100 - Copy.acf` — and reading it makes one
/// installed game look like two.
fn isAppManifest(name: []const u8) bool {
    const prefix = "appmanifest_";
    const suffix = ".acf";
    if (!std.mem.startsWith(u8, name, prefix)) return false;
    if (!std.mem.endsWith(u8, name, suffix)) return false;
    const id = name[prefix.len .. name.len - suffix.len];
    return isDigits(id);
}

/// One entry per AppID. A stale manifest can name a game whose files live elsewhere, so the
/// entry whose install directory actually exists wins.
fn dedupeApps(arena: std.mem.Allocator, io: Io, apps: []const App) ![]App {
    var out: std.ArrayList(App) = .empty;
    for (apps) |a| {
        seen_apps: for (out.items, 0..) |seen, i| {
            if (!std.mem.eql(u8, seen.id, a.id)) continue :seen_apps;
            if (!exists(io, try gameDir(arena, seen)) and exists(io, try gameDir(arena, a))) {
                out.items[i] = a;
            }
            break;
        } else try out.append(arena, a);
    }
    return out.toOwnedSlice(arena);
}

/// Where an app's files live: `<library>/steamapps/common/<installdir>`.
pub fn gameDir(arena: std.mem.Allocator, app: App) ![]u8 {
    return std.Io.Dir.path.join(arena, &.{ app.library, "steamapps", "common", app.install_dir });
}

/// Match `query` as an AppID when it is all digits, otherwise as a name fragment.
/// Prints the candidates and returns null when a name is ambiguous or unknown.
pub fn resolveApp(out: *Io.Writer, arena: std.mem.Allocator, apps: []const App, query: []const u8) !?App {
    const by_id = isDigits(query);

    var matches: std.ArrayList(App) = .empty;
    for (apps) |a| {
        const hit = if (by_id)
            std.mem.eql(u8, a.id, query)
        else
            std.ascii.findIgnoreCase(a.name, query) != null;
        if (hit) try matches.append(arena, a);
    }

    if (matches.items.len == 1) return matches.items[0];

    if (matches.items.len == 0) {
        try out.print("no installed game matches '{s}'. Installed games:\n\n", .{query});
        for (apps) |a| try out.print("  {s: <9} {s}\n", .{ a.id, a.name });
    } else {
        try out.print("'{s}' matches several games — narrow it, or pass the AppID:\n\n", .{query});
        for (matches.items) |a| try out.print("  {s: <9} {s}\n", .{ a.id, a.name });
    }
    return null;
}

/// Every Steamworks library in the game's install tree, backups excluded.
pub fn findTargets(arena: std.mem.Allocator, io: Io, game_dir: []const u8) ![]Target {
    var dir = try Io.Dir.cwd().openDir(io, game_dir, .{ .iterate = true });
    defer dir.close(io);

    var found: std.ArrayList(Target) = .empty;
    var walker = try dir.walk(arena);
    defer walker.deinit();

    while (try walker.next(io)) |entry| {
        if (entry.kind != .file) continue;

        // A `_o` backup names a target too. An install interrupted between the rename and
        // the copy leaves only the backup behind, and that slot still has to be reachable —
        // otherwise the tool cannot restore the original it just moved aside.
        const name = if (steam_lib.isProxied(entry.basename))
            try arena.dupe(u8, entry.basename)
        else if (try steam_lib.originalName(arena, entry.basename)) |n|
            n
        else
            continue;

        const holder = try std.Io.Dir.path.join(arena, &.{ game_dir, std.Io.Dir.path.dirname(entry.path) orelse "" });
        const path = try std.Io.Dir.path.join(arena, &.{ holder, name });
        for (found.items) |f| {
            if (std.mem.eql(u8, f.path, path)) break;
        } else try found.append(arena, .{ .dir = holder, .name = name, .path = path });
    }

    return found.toOwnedSlice(arena);
}

/// Refuse to install a build the game cannot load. The dynamic linker binds every
/// `steam_api` import when the game starts, so a name the game imports and smoke does not
/// export aborts the process before smoke's own code runs — there is no log to read
/// afterwards, only a loader error. The reverse direction is harmless: smoke exporting more
/// than the original had just leaves forwarding slots nothing ever calls.
pub fn checkImports(
    out: *Io.Writer,
    arena: std.mem.Allocator,
    io: Io,
    game_dir: []const u8,
) !void {
    for (try findImporters(arena, io, game_dir)) |e| {
        const artifact = e.binary.artifact();
        if (!exists(io, artifact)) continue;

        const exe_path = try std.Io.Dir.path.join(arena, &.{ game_dir, e.rel });
        const imports = try steamSymbols(arena, io, exe_path, .imported);
        const exports = try steamSymbols(arena, io, artifact, .exported);

        var missing: std.ArrayList([]const u8) = .empty;
        for (imports) |want| {
            for (exports) |have| {
                if (std.mem.eql(u8, want, have)) break;
            } else try missing.append(arena, want);
        }

        if (missing.items.len > 0) {
            try out.print("{s} imports {d} symbol(s) {s} does not export:\n", .{
                e.rel, missing.items.len, std.Io.Dir.path.basename(artifact),
            });
            for (missing.items) |m| try out.print("    {s}\n", .{m});
            return fail(out, "installing would stop the game loading — nothing changed", .{});
        }
        try out.print("checked  {s}: all {d} steam_api imports are exported\n", .{ e.rel, imports.len });
    }
}

const SymbolKind = enum { imported, exported };

/// The `steam_api` symbols an ELF or PE image imports or provides.
fn steamSymbols(
    arena: std.mem.Allocator,
    io: Io,
    path: []const u8,
    kind: SymbolKind,
) ![][]const u8 {
    const bytes = try Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(max_lib_bytes));
    if (std.mem.startsWith(u8, bytes, "MZ")) return peSteamSymbols(arena, bytes, kind);
    const syms = elf.dynamicSymbols(arena, bytes) catch return &.{};

    var out: std.ArrayList([]const u8) = .empty;
    for (syms) |s| {
        if (s.defined != (kind == .exported)) continue;
        // The flat surface is the part the loader binds by name; interface access goes
        // through vtables, which no linker resolves. Variables count too: smoke cannot
        // forward one, so a game that imports one must be refused rather than misread.
        if (!std.mem.startsWith(u8, s.name, "Steam") and !std.mem.startsWith(u8, s.name, "g_pSteam")) continue;
        try out.append(arena, s.name);
    }
    return out.toOwnedSlice(arena);
}

/// The names a PE image imports from a `steam_api*.dll`, or all the names it exports. A PE
/// import records its DLL, so the DLL name selects the imports, not a name prefix.
fn peSteamSymbols(arena: std.mem.Allocator, bytes: []const u8, kind: SymbolKind) ![][]const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    switch (kind) {
        .imported => for (pe.imports(arena, bytes) catch return &.{}) |import| {
            if (steam_lib.isProxied(import.dll)) try out.append(arena, import.name);
        },
        .exported => for (pe.exports(arena, bytes) catch return &.{}) |name| {
            try out.append(arena, name);
        },
    }
    return out.toOwnedSlice(arena);
}

/// Every image in the game's tree that imports `steam_api` symbols — whatever the loader
/// will actually bind against smoke. It is not always the executable: a Unity title links
/// Steamworks from a plugin (`libCSteamworks.so`) and its game binary imports nothing, so
/// checking only executables would pass vacuously on exactly the games that need it.
fn findImporters(arena: std.mem.Allocator, io: Io, game_dir: []const u8) ![]Executable {
    var dir = try Io.Dir.cwd().openDir(io, game_dir, .{ .iterate = true });
    defer dir.close(io);

    var found: std.ArrayList(Executable) = .empty;
    var walker = try dir.walk(arena);
    defer walker.deinit();

    while (try walker.next(io)) |entry| {
        if (entry.kind != .file) continue;
        if (entry.depth() > executable_search_depth) continue;
        // Never check a steam_api library against itself.
        if (steam_lib.isProxied(entry.basename) or steam_lib.isBackup(entry.basename)) continue;

        const path = try std.Io.Dir.path.join(arena, &.{ game_dir, entry.path });
        const binary = try identifyFile(io, path) orelse continue;
        if ((try steamSymbols(arena, io, path, .imported)).len == 0) continue;

        try found.append(arena, .{ .rel = try arena.dupe(u8, entry.path), .binary = binary });
    }

    return found.toOwnedSlice(arena);
}

/// An ELF or PE image in the game's tree that imports `steam_api` symbols.
const Executable = struct {
    /// Path relative to the install directory — Steam's working directory for the game.
    rel: []const u8,
    binary: steam_lib.Binary,
};

/// How deep to look for an importer. Games keep executables and plugins at the top or just
/// under it (`game.x86_64`, `_linux/game.bin`, `Game_Data/Plugins/x86_64/lib.so`); a full walk
/// would open every one of the thousands of data files to read a header.
const executable_search_depth = 4;

test "isAppManifest accepts only Steam's exact naming" {
    try std.testing.expect(isAppManifest("appmanifest_100100.acf"));
    try std.testing.expect(isAppManifest("appmanifest_480.acf"));
    // The case that made one installed game resolve as two.
    try std.testing.expect(!isAppManifest("appmanifest_100100 - Copy.acf"));
    try std.testing.expect(!isAppManifest("appmanifest_100100.acf.bak"));
    try std.testing.expect(!isAppManifest("appmanifest_.acf"));
    try std.testing.expect(!isAppManifest("appmanifest_abc.acf"));
    try std.testing.expect(!isAppManifest("appworkshop_100100.acf"));
}
