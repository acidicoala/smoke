//! The `proxy`, `hook`, `self-load`, and `original` modes: put smoke in front of a game, and take it out again.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;

const build_options = @import("build_options");
const discovery = @import("discovery.zig");
const files = @import("files.zig");
const pe = @import("../pe.zig");
const steam_lib = @import("../steam_lib.zig");
const steam_control = @import("../steam_control.zig");

const exists = files.exists;
const fail = files.fail;
const hasMarker = files.hasMarker;
const identifyFile = files.identifyFile;
const identifyTarget = files.identifyTarget;
const isSmoke = files.isSmoke;
const max_lib_bytes = files.max_lib_bytes;
const writeConfigIfAbsent = files.writeConfigIfAbsent;
const App = discovery.App;
const Target = discovery.Target;
const checkImports = discovery.checkImports;

/// A string in every Koaloader build, so cleanup removes only a loader that `hook` put there.
const koaloader_marker = "Koaloader";
const koaloader_config = "Koaloader.config.json";

/// The files `hook` copies into the install folder, named as their build artifacts.
pub const hook_libs = [_][]const u8{
    std.Io.Dir.path.basename((steam_lib.Binary{ .format = .elf, .arch = .x64 }).artifact()),
    std.Io.Dir.path.basename((steam_lib.Binary{ .format = .elf, .arch = .x86 }).artifact()),
};

/// The smoke builds that a Windows `hook` copies beside the game's executable.
const windows_hook_libs = [_][]const u8{
    std.Io.Dir.path.basename((steam_lib.Binary{ .format = .pe, .arch = .x64 }).artifact()),
    std.Io.Dir.path.basename((steam_lib.Binary{ .format = .pe, .arch = .x86 }).artifact()),
};

pub fn runProxy(
    out: *Io.Writer,
    arena: std.mem.Allocator,
    io: Io,
    targets: []const Target,
    game_dir: []const u8,
    app: App,
    launch: bool,
) !void {
    try checkImports(out, arena, io, game_dir);

    var installed: usize = 0;
    for (targets) |t| {
        const backup = try steam_lib.backupName(arena, t.name);
        const backup_path = try std.Io.Dir.path.join(arena, &.{ t.dir, backup });

        // Identify from whichever of the pair is on disk: after an interrupted install only
        // the backup is left, and it describes the same image.
        const binary = try identifyTarget(io, t.path, backup_path) orelse {
            try out.print("skip     {s} — unrecognized image format\n", .{t.path});
            continue;
        };
        const artifact = binary.artifact();
        if (!exists(io, artifact)) {
            try out.print("skip     {s} — {s} not built (run: {s})\n", .{ t.path, artifact, binary.buildCommand() });
            continue;
        }

        // A backup already present means the genuine library is preserved, so the rename is
        // done. Refuse only when some other file is standing in — a missing one is just an
        // interrupted install to finish, and smoke is never renamed over the original.
        if (exists(io, backup_path)) {
            if (exists(io, t.path) and !try isSmoke(arena, io, t.path)) {
                try out.print("skip     {s} — {s} exists but the library in place is not smoke\n", .{ t.path, backup });
                continue;
            }
        } else {
            try Io.Dir.cwd().rename(t.path, Io.Dir.cwd(), backup_path, io);
            try out.print("renamed  {s} -> {s}\n", .{ t.path, backup });
        }

        try Io.Dir.cwd().copyFile(artifact, Io.Dir.cwd(), t.path, io, .{});
        try out.print("installed {s} -> {s}\n", .{ artifact, t.path });

        try writeConfigIfAbsent(out, arena, io, t.dir);
        installed += 1;
    }

    if (installed == 0) return fail(out, "nothing installed", .{});

    if (launch) {
        try out.print("\nlaunching steam://rungameid/{s}\n", .{app.id});
        try out.flush();
        // Cross-platform: a Steam URL open on Windows, a `steam <url>` spawn on Linux.
        try steam_control.launch(arena, io, app.id);
    } else {
        try out.print("\nnot launching (--no-launch); start the game from Steam when ready\n", .{});
    }
    try out.print("log      smoke.log.jsonl, written beside each proxy listed above\n", .{});
}

pub fn runHook(
    out: *Io.Writer,
    arena: std.mem.Allocator,
    io: Io,
    targets: []const Target,
    game_dir: []const u8,
    loader: ?[]const u8,
) !void {
    // Hook mode leaves the game's library alone: smoke is injected alongside it, so the
    // only setup is a config the loaded proxy can find in the game's working directory.
    for (targets) |t| {
        if (try isSmoke(arena, io, t.path)) {
            try out.print(
                "warning  {s} is smoke — hook mode expects the genuine library; run `original` first\n",
                .{t.path},
            );
        }
    }

    try writeConfigIfAbsent(out, arena, io, game_dir);

    // `LD_PRELOAD` loads only ELF images, so a Windows game run through Proton takes smoke
    // through a loader DLL instead.
    var native = false;
    for (targets) |t| {
        const backup_path = try std.Io.Dir.path.join(arena, &.{ t.dir, try steam_lib.backupName(arena, t.name) });
        const binary = try identifyTarget(io, t.path, backup_path) orelse continue;
        if (binary.format == .elf) native = true;
    }
    if (!native) {
        const dll = loader orelse return fail(out, "a Windows game takes smoke through Koaloader: pass --loader <a Koaloader DLL that the game's .exe imports>", .{});
        return runHookWindows(out, arena, io, game_dir, dll);
    }

    // Steam runs a launch option in the install folder, so smoke goes there and is named by a
    // relative path. An absolute path breaks on any folder name with a space, because the
    // loader splits `LD_PRELOAD` on spaces as well as colons and cannot escape either. Both
    // word sizes are listed, as Steam lists its overlay; the loader skips the one that does
    // not match the game.
    var preload: std.ArrayList([]const u8) = .empty;
    for ([_]steam_lib.Arch{ .x64, .x86 }) |arch| {
        const binary: steam_lib.Binary = .{ .format = .elf, .arch = arch };
        const artifact = binary.artifact();
        if (!exists(io, artifact)) {
            try out.print("skip     {s} not built (run: {s})\n", .{ artifact, binary.buildCommand() });
            continue;
        }
        const name = std.Io.Dir.path.basename(artifact);
        const dest = try std.Io.Dir.path.join(arena, &.{ game_dir, name });
        try Io.Dir.cwd().copyFile(artifact, Io.Dir.cwd(), dest, io, .{});
        try out.print("installed {s} -> {s}\n", .{ artifact, dest });
        try preload.append(arena, name);
    }
    if (preload.items.len == 0) return fail(out, "nothing to preload", .{});

    try out.print("\nSet this as the game's Steam launch option, then start it normally:\n\n    {s}\n\n", .{
        try launchOption(arena, preload.items),
    });
    try out.print("`$LD_PRELOAD` keeps what Steam preloads itself, such as the overlay.\n", .{});
    try out.print("log      {s}/smoke.log.jsonl (after the game runs)\n", .{game_dir});
}

/// The launch option that preloads `libs` from the install folder ahead of whatever Steam
/// preloads itself.
fn launchOption(arena: std.mem.Allocator, libs: []const []const u8) ![]u8 {
    var line: std.ArrayList(u8) = .empty;
    try line.appendSlice(arena, "LD_PRELOAD=\"");
    for (libs) |l| {
        try line.appendSlice(arena, "./");
        try line.appendSlice(arena, l);
        try line.append(arena, ':');
    }
    try line.appendSlice(arena, "$LD_PRELOAD\" %command%");
    return line.toOwnedSlice(arena);
}

/// Set up hook mode for a Windows game under Proton: Koaloader's `<name>.dll` beside the
/// executable that imports `<name>.dll`, smoke beside it, and a Koaloader config that loads
/// smoke. `WINEDLLOVERRIDES` then makes Wine load the copy in the game folder.
fn runHookWindows(out: *Io.Writer, arena: std.mem.Allocator, io: Io, game_dir: []const u8, loader: []const u8) !void {
    const loader_name = std.Io.Dir.path.basename(loader);
    if (!std.ascii.endsWithIgnoreCase(loader_name, ".dll")) return fail(out, "--loader must name a .dll", .{});
    if (!try hasMarker(arena, io, loader, koaloader_marker)) return fail(out, "{s} is not a Koaloader build", .{loader});

    const loader_binary = try identifyFile(io, loader) orelse return fail(out, "{s} is not a PE image", .{loader});
    const host = try findLoaderHost(arena, io, game_dir, loader_name, loader_binary.arch) orelse {
        try reportLoaderChoices(out, arena, io, game_dir, loader, loader_binary.arch);
        return fail(out, "no {t} .exe in the install folder loads {s}; pick a Koaloader DLL of the game's bitness that its executable imports or delay-imports", .{ loader_binary.arch, loader_name });
    };
    const host_dir = std.Io.Dir.path.dirname(host.path) orelse game_dir;
    try out.print("host     {s} loads {s} {s}\n", .{ host.path, loader_name, switch (host.link) {
        .import => "at startup",
        .delay_import => "as a delay import, on the first call into it",
        .local_import => "through a DLL beside it",
    } });

    const smoke: steam_lib.Binary = .{ .format = .pe, .arch = host.binary.arch };
    const artifact = smoke.artifact();
    if (!exists(io, artifact)) return fail(out, "{s} not built (run: {s})", .{ artifact, smoke.buildCommand() });

    const loader_dest = try std.Io.Dir.path.join(arena, &.{ host_dir, loader_name });
    if (exists(io, loader_dest) and !try hasMarker(arena, io, loader_dest, koaloader_marker)) {
        return fail(out, "{s} exists and is not Koaloader; leaving it alone", .{loader_dest});
    }
    try Io.Dir.cwd().copyFile(loader, Io.Dir.cwd(), loader_dest, io, .{});
    try out.print("installed {s} -> {s}\n", .{ loader, loader_dest });

    const smoke_name = std.Io.Dir.path.basename(artifact);
    const smoke_dest = try std.Io.Dir.path.join(arena, &.{ host_dir, smoke_name });
    try Io.Dir.cwd().copyFile(artifact, Io.Dir.cwd(), smoke_dest, io, .{});
    try out.print("installed {s} -> {s}\n", .{ artifact, smoke_dest });

    // Koaloader resolves a module path against the working directory, which is the install
    // folder in a Steam launch.
    const module = smoke_dest[game_dir.len + 1 ..];
    const config_path = try std.Io.Dir.path.join(arena, &.{ host_dir, koaloader_config });
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = config_path, .data = try koaloaderConfig(arena, std.Io.Dir.path.basename(host.path), module) });
    try out.print("config   {s}\n", .{config_path});
    try writeConfigIfAbsent(out, arena, io, host_dir);

    if (builtin.target.os.tag == .windows) {
        // Native Windows loads the DLL in the game folder before the system one, so there is no
        // launch option to set — starting the game is enough.
        try out.print("\nWindows loads the DLL in the game folder before the system one, so just start the game from Steam — no launch option.\n\n", .{});
    } else {
        const stem = loader_name[0 .. loader_name.len - ".dll".len];
        const option = try arena.print("WINEDLLOVERRIDES=\"{s}=n,b\" %command%", .{stem});
        try out.print("\nUnder Proton, set this launch option (n,b: the DLL in the game folder before Wine's own):\n\n    ./gametest <game> option '{s}'\n\n", .{option});
    }
    try out.print("log      {s}/smoke.log.jsonl (after the game runs)\n", .{host_dir});
}

/// Set up self-load for a Windows game: smoke copied beside the executable under the name of
/// a system DLL that the executable loads, such as `dinput8.dll`. The game then loads smoke
/// with no loader, and smoke forwards that DLL's exports to the genuine system copy. `dll` is
/// one of the names the build poses as; without it, the first one the executable loads wins.
pub fn runSelfLoad(
    out: *Io.Writer,
    arena: std.mem.Allocator,
    io: Io,
    targets: []const Target,
    game_dir: []const u8,
    dll: ?[]const u8,
) !void {
    for (targets) |t| {
        const backup_path = try std.Io.Dir.path.join(arena, &.{ t.dir, try steam_lib.backupName(arena, t.name) });
        const binary = try identifyTarget(io, t.path, backup_path) orelse continue;
        if (binary.format == .elf) return fail(out, "self-load is for a Windows game; a Linux game takes smoke through `hook`", .{});
        if (try isSmoke(arena, io, t.path)) {
            try out.print("warning  {s} is smoke — self-load expects the genuine library; run `original` first\n", .{t.path});
        }
    }

    const candidates: []const []const u8 = if (dll) |d| blk: {
        const stem = selfLoadStem(d) orelse return fail(out, "smoke poses as {s} only, not '{s}'", .{ try selfLoadList(arena), d });
        break :blk &.{stem};
    } else build_options.self_load_dlls;

    const host, const stem = found: for (candidates) |stem| {
        const name = try arena.print("{s}.dll", .{stem});
        for ([_]steam_lib.Arch{ .x64, .x86 }) |arch| {
            if (try findLoaderHost(arena, io, game_dir, name, arch)) |host| break :found .{ host, stem };
        }
    } else return fail(out, "no .exe in the install folder loads {s}.dll; self-load needs an executable that imports or delay-imports one of them", .{try selfLoadList(arena)});

    const name = try arena.print("{s}.dll", .{stem});
    const host_dir = std.Io.Dir.path.dirname(host.path) orelse game_dir;
    try out.print("host     {s} loads {s} {s}\n", .{ host.path, name, switch (host.link) {
        .import => "at startup",
        .delay_import => "as a delay import, on the first call into it",
        .local_import => "through a DLL beside it",
    } });

    const smoke: steam_lib.Binary = .{ .format = .pe, .arch = host.binary.arch };
    const artifact = smoke.artifact();
    if (!exists(io, artifact)) return fail(out, "{s} not built (run: {s})", .{ artifact, smoke.buildCommand() });

    const dest = try std.Io.Dir.path.join(arena, &.{ host_dir, name });
    if (exists(io, dest) and !try isSmoke(arena, io, dest)) {
        return fail(out, "{s} exists and is not smoke (Koaloader from `hook`? run `original` first); leaving it alone", .{dest});
    }
    try Io.Dir.cwd().copyFile(artifact, Io.Dir.cwd(), dest, io, .{});
    try out.print("installed {s} -> {s}\n", .{ artifact, dest });
    try writeConfigIfAbsent(out, arena, io, host_dir);

    if (builtin.target.os.tag == .windows) {
        try out.print("\nWindows loads the DLL in the game folder before the system one, so just start the game from Steam — no launch option.\n\n", .{});
    } else {
        const option = try arena.print("WINEDLLOVERRIDES=\"{s}=n,b\" %command%", .{stem});
        try out.print("\nUnder Proton, set this launch option (n,b: the DLL in the game folder before Wine's own):\n\n    ./gametest <game> option '{s}'\n\n", .{option});
    }
    try out.print("log      {s}/smoke.log.jsonl (after the game runs)\n", .{host_dir});
}

/// The self-load name that `dll` names, as `dinput8`, `dinput8.dll`, or `DINPUT8.DLL`.
fn selfLoadStem(dll: []const u8) ?[]const u8 {
    const stem = if (std.ascii.endsWithIgnoreCase(dll, ".dll")) dll[0 .. dll.len - ".dll".len] else dll;
    for (build_options.self_load_dlls) |known| {
        if (std.ascii.eqlIgnoreCase(stem, known)) return known;
    }
    return null;
}

fn selfLoadList(arena: std.mem.Allocator) ![]const u8 {
    return std.mem.join(arena, ".dll, ", build_options.self_load_dlls);
}

fn koaloaderConfig(arena: std.mem.Allocator, exe: []const u8, module: []const u8) ![]u8 {
    var forward = try arena.dupe(u8, module);
    std.mem.replaceScalar(u8, forward, '\\', '/');
    _ = &forward;
    return arena.print(
        \\{{
        \\  "logging": true,
        \\  "enabled": true,
        \\  "auto_load": false,
        \\  "targets": ["{s}"],
        \\  "modules": [{{ "path": "{s}", "required": true }}]
        \\}}
        \\
    , .{ exe, forward });
}

/// How a host executable comes to load the loader DLL.
const Link = enum { import, delay_import, local_import };

const LoaderHost = struct { path: []const u8, binary: steam_lib.Binary, link: Link };

/// A game executable of `arch` near the top of the install folder, with the DLL names it
/// links: its import table and its delay-import table.
const ExeLinks = struct {
    path: []const u8,
    binary: steam_lib.Binary,
    imports: []const pe.Import,
    delayed: []const []const u8,

    /// An import table that names only `KERNEL32.dll` is the mark of a packer such as
    /// SteamStub DRM: the stub loads the real imports itself after it unpacks the code.
    fn isPacked(self: ExeLinks) bool {
        if (self.imports.len == 0) return false;
        for (self.imports) |import| {
            if (!std.ascii.eqlIgnoreCase(import.dll, "KERNEL32.dll")) return false;
        }
        return true;
    }
};

fn gameExes(arena: std.mem.Allocator, io: Io, game_dir: []const u8, arch: steam_lib.Arch) ![]const ExeLinks {
    var found: std.ArrayList(ExeLinks) = .empty;
    var dir = try Io.Dir.cwd().openDir(io, game_dir, .{ .iterate = true });
    defer dir.close(io);
    var walker = try dir.walk(arena);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        if (entry.kind != .file or entry.depth() > 1) continue;
        if (!std.ascii.endsWithIgnoreCase(entry.basename, ".exe")) continue;
        // Unity's crash reporter imports system DLLs too, but it is not the game.
        if (std.ascii.findIgnoreCase(entry.basename, "CrashHandler") != null) continue;
        const path = try std.Io.Dir.path.join(arena, &.{ game_dir, entry.path });
        const binary = try identifyFile(io, path) orelse continue;
        if (binary.format != .pe or binary.arch != arch) continue;
        const bytes = try Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(max_lib_bytes));
        const imports = pe.imports(arena, bytes) catch continue;
        const delayed = pe.delayImportDlls(arena, bytes) catch &.{};
        try found.append(arena, .{ .path = path, .binary = binary, .imports = imports, .delayed = delayed });
    }
    return found.toOwnedSlice(arena);
}

/// A Windows executable in the install folder, near its top, that loads `dll`: through its
/// import table, its delay-import table, or a DLL beside it that imports `dll`. A Unity
/// executable imports only `UnityPlayer.dll`, which imports the system DLLs.
fn findLoaderHost(arena: std.mem.Allocator, io: Io, game_dir: []const u8, dll: []const u8, arch: steam_lib.Arch) !?LoaderHost {
    for (try gameExes(arena, io, game_dir, arch)) |exe| {
        const link = try exeLink(arena, io, exe, dll) orelse continue;
        return .{ .path = exe.path, .binary = exe.binary, .link = link };
    }
    return null;
}

fn exeLink(arena: std.mem.Allocator, io: Io, exe: ExeLinks, dll: []const u8) !?Link {
    for (exe.imports) |import| {
        if (std.ascii.eqlIgnoreCase(import.dll, dll)) return .import;
    }
    for (exe.delayed) |name| {
        if (std.ascii.eqlIgnoreCase(name, dll)) return .delay_import;
    }
    const exe_dir = std.Io.Dir.path.dirname(exe.path) orelse ".";
    locals: for (exe.imports) |import| {
        const local = try std.Io.Dir.path.join(arena, &.{ exe_dir, import.dll });
        const local_bytes = Io.Dir.cwd().readFileAlloc(io, local, arena, .limited(max_lib_bytes)) catch continue :locals;
        for (pe.imports(arena, local_bytes) catch continue :locals) |inner| {
            if (std.ascii.eqlIgnoreCase(inner.dll, dll)) return .local_import;
        }
    }
    return null;
}

fn warnPacked(out: *Io.Writer) !void {
    try out.writeAll(
        \\warning  the .exe imports only KERNEL32.dll: a packer such as SteamStub DRM hides its
        \\         real imports. The stub can load them from system32 and skip the game
        \\         folder, so pick a delay import for --loader.
        \\
    );
}

/// Explain a refused `--loader`: for each game executable, the DLLs it links and the
/// Koaloader DLLs beside `loader` that match one of them.
fn reportLoaderChoices(out: *Io.Writer, arena: std.mem.Allocator, io: Io, game_dir: []const u8, loader: []const u8, arch: steam_lib.Arch) !void {
    // Koaloader ships each DLL as `<name>-<bits>/<name>.dll`, so the release root holds them all.
    const root = std.Io.Dir.path.dirname(std.Io.Dir.path.dirname(loader) orelse ".") orelse ".";
    for (try gameExes(arena, io, game_dir, arch)) |exe| {
        try out.print("exe      {s}\n", .{exe.path});
        if (exe.isPacked()) try warnPacked(out);
        var names: std.ArrayList([]const u8) = .empty;
        for (exe.imports) |import| try names.append(arena, import.dll);
        try names.appendSlice(arena, exe.delayed);
        try out.print("         delay imports: {d}\n", .{exe.delayed.len});
        var matched = false;
        candidates: for (names.items, 0..) |name, i| {
            if (seenBefore(names.items[0..i], name)) continue :candidates;
            const candidate = try koaloaderDll(arena, root, name, arch) orelse continue :candidates;
            if (!exists(io, candidate)) continue :candidates;
            const how = if (i < exe.imports.len) "import" else "delay import";
            try out.print("         try --loader {s}  ({s})\n", .{ candidate, how });
            matched = true;
        }
        if (!matched) try out.print("         no Koaloader DLL under {s} matches a DLL that it links\n", .{root});
    }
}

fn seenBefore(names: []const []const u8, name: []const u8) bool {
    for (names) |n| {
        if (std.ascii.eqlIgnoreCase(n, name)) return true;
    }
    return false;
}

/// The path of Koaloader's build of `dll` for `arch` under the release root, such as
/// `<root>/dinput8-64/dinput8.dll` for `DINPUT8.dll`.
fn koaloaderDll(arena: std.mem.Allocator, root: []const u8, dll: []const u8, arch: steam_lib.Arch) !?[]const u8 {
    if (!std.ascii.endsWithIgnoreCase(dll, ".dll")) return null;
    const stem = try std.ascii.allocLowerString(arena, dll[0 .. dll.len - ".dll".len]);
    const bits = switch (arch) {
        .x64 => "64",
        .x86 => "32",
    };
    return try std.Io.Dir.path.join(arena, &.{ root, try arena.print("{s}-{s}", .{ stem, bits }), try arena.print("{s}.dll", .{stem}) });
}

/// The names of the Windows executables near the top of the install folder. Under Proton a
/// game process carries its executable's name.
pub fn exeNames(arena: std.mem.Allocator, io: Io, game_dir: []const u8) ![]const []const u8 {
    var names: std.ArrayList([]const u8) = .empty;
    var dir = try Io.Dir.cwd().openDir(io, game_dir, .{ .iterate = true });
    defer dir.close(io);
    var walker = try dir.walk(arena);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        if (entry.kind != .file or entry.depth() > 1) continue;
        if (std.ascii.endsWithIgnoreCase(entry.basename, ".exe")) try names.append(arena, try arena.dupe(u8, entry.basename));
    }
    return names.toOwnedSlice(arena);
}

pub fn runOriginal(
    out: *Io.Writer,
    arena: std.mem.Allocator,
    io: Io,
    targets: []const Target,
    game_dir: []const u8,
) !void {
    var restored: usize = 0;
    for (targets) |t| {
        const backup = try steam_lib.backupName(arena, t.name);
        const backup_path = try std.Io.Dir.path.join(arena, &.{ t.dir, backup });
        if (!exists(io, backup_path)) continue;

        // Only ever delete a file that is smoke; a real library is never removed.
        if (exists(io, t.path)) {
            if (!try isSmoke(arena, io, t.path)) {
                try out.print("skip     {s} — not smoke, leaving it alone\n", .{t.path});
                continue;
            }
            try Io.Dir.cwd().deleteFile(io, t.path);
        }
        try Io.Dir.cwd().rename(backup_path, Io.Dir.cwd(), t.path, io);
        try out.print("restored {s} -> {s}\n", .{ backup_path, t.name });
        restored += 1;
    }

    var removed: usize = 0;
    for (hook_libs ++ windows_hook_libs) |name| {
        const path = try std.Io.Dir.path.join(arena, &.{ game_dir, name });
        if (!exists(io, path)) continue;
        if (!try isSmoke(arena, io, path)) {
            try out.print("skip     {s} — not smoke, leaving it alone\n", .{path});
            continue;
        }
        try Io.Dir.cwd().deleteFile(io, path);
        try out.print("removed  {s}\n", .{path});
        removed += 1;
    }

    // smoke from `self-load`, under a system DLL's name.
    for (build_options.self_load_dlls) |stem| {
        const path = try std.Io.Dir.path.join(arena, &.{ game_dir, try arena.print("{s}.dll", .{stem}) });
        if (!exists(io, path) or !try isSmoke(arena, io, path)) continue;
        try Io.Dir.cwd().deleteFile(io, path);
        try out.print("removed  {s}\n", .{path});
        removed += 1;
    }

    // Koaloader from a Windows `hook`: its DLLs carry the marker, and its config sits beside.
    var dir = try Io.Dir.cwd().openDir(io, game_dir, .{ .iterate = true });
    defer dir.close(io);
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind != .file) continue;
        const is_config = std.mem.eql(u8, entry.name, koaloader_config);
        if (!is_config and !std.ascii.endsWithIgnoreCase(entry.name, ".dll")) continue;
        const path = try std.Io.Dir.path.join(arena, &.{ game_dir, entry.name });
        if (!is_config and !try hasMarker(arena, io, path, koaloader_marker)) continue;
        try Io.Dir.cwd().deleteFile(io, path);
        try out.print("removed  {s}\n", .{path});
        removed += 1;
    }

    if (restored == 0 and removed == 0) {
        try out.print("nothing to restore — no `_o` backup and no hook copy found\n", .{});
        return;
    }
    try out.print("\nsmoke.config.zon and smoke.log.jsonl are left in place as evidence\n", .{});
    // A launch option that still preloads a removed file only makes the loader print an
    // error, but it would load smoke again on the next `hook` install.
    if (removed != 0) try out.print("clear the launch option as well: ./gametest <game> option\n", .{});
}

test "the Koaloader config loads smoke by a forward-slash path for one executable" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const config = try koaloaderConfig(arena.allocator(), "ExampleGame.exe", "bin\\smoke32.dll");
    const parsed = try std.json.parseFromSliceLeaky(struct {
        logging: bool,
        enabled: bool,
        auto_load: bool,
        targets: []const []const u8,
        modules: []const struct { path: []const u8, required: bool },
    }, arena.allocator(), config, .{});
    try std.testing.expect(!parsed.auto_load);
    try std.testing.expectEqualStrings("ExampleGame.exe", parsed.targets[0]);
    try std.testing.expectEqualStrings("bin/smoke32.dll", parsed.modules[0].path);
}

test "koaloaderDll maps a linked DLL name onto Koaloader's folder layout" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // The separator is the host's, as for any path that `gametest` builds.
    const join = std.Io.Dir.path.join;
    try std.testing.expectEqualStrings(try join(a, &.{ "K", "dinput8-64", "dinput8.dll" }), (try koaloaderDll(a, "K", "DINPUT8.dll", .x64)).?);
    try std.testing.expectEqualStrings(try join(a, &.{ "K", "version-32", "version.dll" }), (try koaloaderDll(a, "K", "VERSION.dll", .x86)).?);
    try std.testing.expectEqual(@as(?[]const u8, null), try koaloaderDll(a, "K", "steam_api64.drv", .x64));
}

test "an import table of KERNEL32.dll alone marks a packed executable" {
    const kernel = [_]pe.Import{ .{ .dll = "KERNEL32.dll", .name = "LoadLibraryA" }, .{ .dll = "kernel32.dll", .name = "GetProcAddress" } };
    const mixed = kernel ++ [_]pe.Import{.{ .dll = "VERSION.dll", .name = "GetFileVersionInfoW" }};
    const base: ExeLinks = .{ .path = "Game.exe", .binary = .{ .format = .pe, .arch = .x64 }, .imports = &kernel, .delayed = &.{} };
    try std.testing.expect(base.isPacked());
    var other = base;
    other.imports = &mixed;
    try std.testing.expect(!other.isPacked());
    other.imports = &.{};
    try std.testing.expect(!other.isPacked());
}

test "exeLink prefers the import table, then the delay-import table" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const imports = [_]pe.Import{.{ .dll = "VERSION.dll", .name = "GetFileVersionInfoW" }};
    const delayed = [_][]const u8{ "DINPUT8.dll", "VERSION.dll" };
    const exe: ExeLinks = .{ .path = "/nonexistent/Game.exe", .binary = .{ .format = .pe, .arch = .x64 }, .imports = &imports, .delayed = &delayed };
    try std.testing.expectEqual(Link.import, (try exeLink(arena.allocator(), std.testing.io, exe, "version.dll")).?);
    try std.testing.expectEqual(Link.delay_import, (try exeLink(arena.allocator(), std.testing.io, exe, "dinput8.dll")).?);
    try std.testing.expectEqual(@as(?Link, null), try exeLink(arena.allocator(), std.testing.io, exe, "winmm.dll"));
}

test "selfLoadStem accepts a name the build poses as, in any case and with or without .dll" {
    try std.testing.expectEqualStrings("winhttp", selfLoadStem("WINHTTP.DLL").?);
    try std.testing.expectEqualStrings("version", selfLoadStem("version").?);
    try std.testing.expectEqualStrings("winmm", selfLoadStem("winmm.dll").?);
    try std.testing.expectEqual(@as(?[]const u8, null), selfLoadStem("dinput8.dll"));
    try std.testing.expectEqual(@as(?[]const u8, null), selfLoadStem("steam_api64.dll"));
}

test "launchOption preloads relative paths ahead of Steam's own list" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const line = try launchOption(arena.allocator(), &hook_libs);
    try std.testing.expectEqualStrings("LD_PRELOAD=\"./libsmoke64.so:./libsmoke32.so:$LD_PRELOAD\" %command%", line);
    // No space may appear inside the list: the loader would split the path there.
    const list = line["LD_PRELOAD=\"".len..std.mem.find(u8, line, "\" %command%").?];
    try std.testing.expect(std.mem.findScalar(u8, list, ' ') == null);
}
