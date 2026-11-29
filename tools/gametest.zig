//! Dev harness for the runtime validation pass: find an installed game's Steamworks
//! library, stand smoke in for it (or put the original back), set the game's Steam launch
//! option and Steam Play tool, and run the game and check smoke's log without a person.
//!
//! Not part of the shipped artifact — built by `zig build gametest`, run via `./gametest`.

const std = @import("std");
const Io = std.Io;

const discovery = @import("gametest/discovery.zig");
const elf = @import("elf.zig");
const files = @import("gametest/files.zig");
const install = @import("gametest/install.zig");
const log = @import("gametest/log.zig");
const pe = @import("pe.zig");
const play = @import("gametest/play.zig");
const steam_control = @import("steam_control.zig");
const steam_devtools = @import("steam_devtools.zig");
const steam_lib = @import("steam_lib.zig");
const vdf = @import("vdf.zig");

const fail = files.fail;
const runHook = install.runHook;
const runOriginal = install.runOriginal;
const runProxy = install.runProxy;
const runSelfLoad = install.runSelfLoad;
const runCompat = play.runCompat;
const runGame = play.runGame;
const runOption = play.runOption;
const runStop = play.runStop;
const runLog = log.runLog;
const findApps = discovery.findApps;
const findSteamRoot = discovery.findSteamRoot;
const findTargets = discovery.findTargets;
const gameDir = discovery.gameDir;
const readLibraries = discovery.readLibraries;
const resolveApp = discovery.resolveApp;

const Mode = enum { proxy, hook, @"self-load", original, log, option, compat, run, stop };

const usage =
    \\usage: gametest <game> <mode> [<value>] [options]
    \\
    \\  <game>     Steam AppID (480) or part of the installed name ("spacewar")
    \\
    \\  proxy      rename the game's Steamworks library to `_o`, put smoke in its place,
    \\             write a logging config, and launch the game through Steam
    \\  hook       leave the game's library alone and copy smoke beside the game. Prints
    \\             the launch option: LD_PRELOAD for a Linux game, and for a Windows game
    \\             (Proton) WINEDLLOVERRIDES with the Koaloader DLL from --loader
    \\  self-load  for a Windows game: copy smoke beside the game's .exe under the name
    \\             of a system DLL that the .exe loads (<value>: version, dinput8, or
    \\             dxgi; default: the first it loads), so the game loads smoke with no
    \\             loader. Prints the WINEDLLOVERRIDES launch option for Proton
    \\  original   undo `proxy`, `hook`, and `self-load`: restore the renamed library,
    \\             remove smoke and Koaloader
    \\  log        read the smoke.log.jsonl the game left behind
    \\  option     set the game's Steam launch option to <value>; no value clears it
    \\  compat     force the Steam Play tool <value> (proton-stable, proton_experimental);
    \\             no value goes back to the game's default. `option` and `compat`
    \\             restart Steam, because Steam rewrites its config when it exits
    \\  run        start the game through Steam, wait until smoke records a DLC
    \\             decision, print the loaded libraries and the log check, then stop
    \\             the game
    \\  stop       stop the game's processes
    \\
    \\  --no-launch       proxy: set the files up but do not start the game
    \\  --check           log: report the run against the validation checklist
    \\  --loader <dll>    hook: the Koaloader DLL to use for a Windows game, such as
    \\                    Koaloader/version-32/version.dll
    \\  --timeout <secs>  run: how long to wait for the game and for smoke (default 180)
    \\  --keep            run: leave the game running
    \\
;

pub fn main(init: std.process.Init) !void {
    // Everything here lives for one short run, so a single arena owns it all.
    const arena = init.arena.allocator();
    const io = init.io;

    var stdout_buffer: [8 * 1024]u8 = undefined;
    var stdout_writer = Io.File.stdout().writer(io, &stdout_buffer);
    const out = &stdout_writer.interface;
    defer out.flush() catch {};

    const args = try std.process.Args.toSlice(init.minimal.args, arena);
    var positional: std.ArrayList([]const u8) = .empty;
    var launch = true;
    var report: log.Report = .timeline;
    var keep = false;
    var loader: ?[]const u8 = null;
    var timeout_s: u32 = 180;
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--no-launch")) {
            launch = false;
        } else if (std.mem.eql(u8, arg, "--check")) {
            report = .check;
        } else if (std.mem.eql(u8, arg, "--keep")) {
            keep = true;
        } else if (std.mem.eql(u8, arg, "--loader") or std.mem.eql(u8, arg, "--timeout")) {
            i += 1;
            if (i == args.len) return fail(out, "{s} needs a value\n\n{s}", .{ arg, usage });
            if (arg[2] == 'l') {
                loader = args[i];
            } else {
                timeout_s = std.fmt.parseInt(u32, args[i], 10) catch return fail(out, "--timeout takes seconds", .{});
            }
        } else {
            try positional.append(arena, arg);
        }
    }
    if (positional.items.len < 2) return fail(out, "{s}", .{usage});
    const query: ?[]const u8 = positional.items[0];
    const mode: ?Mode = std.meta.stringToEnum(Mode, positional.items[1]) orelse
        return fail(out, "unknown mode '{s}'\n\n{s}", .{ positional.items[1], usage });
    const takes_value = mode.? == .option or mode.? == .compat or mode.? == .@"self-load";
    if (positional.items.len > @as(usize, if (takes_value) 3 else 2)) {
        return fail(out, "unexpected argument '{s}'\n\n{s}", .{ positional.items[positional.items.len - 1], usage });
    }
    const value: ?[]const u8 = if (positional.items.len == 3) positional.items[2] else null;

    const steam_root = try findSteamRoot(arena, io, init.minimal.environ) orelse
        return fail(out, "no Steam installation found (looked for steamapps/libraryfolders.vdf)", .{});

    const libraries = try readLibraries(arena, io, steam_root);
    const apps = try findApps(arena, io, libraries);
    const app = try resolveApp(out, arena, apps, query.?) orelse {
        try out.flush();
        std.process.exit(1);
    };

    const game_dir = try gameDir(arena, app);
    try out.print("game     {s}  (AppID {s})\n", .{ app.name, app.id });
    try out.print("install  {s}\n\n", .{game_dir});

    const targets = try findTargets(arena, io, game_dir);
    if (targets.len == 0) return fail(out, "no Steamworks library found under the install directory", .{});

    switch (mode.?) {
        .proxy => try runProxy(out, arena, io, targets, game_dir, app, launch),
        .hook => try runHook(out, arena, io, targets, game_dir, loader),
        .@"self-load" => try runSelfLoad(out, arena, io, targets, game_dir, value),
        .original => try runOriginal(out, arena, io, targets, game_dir),
        .log => try runLog(out, arena, io, targets, game_dir, report),
        .option => try runOption(out, arena, io, steam_root, app, value orelse ""),
        .compat => try runCompat(out, arena, io, steam_root, app, value),
        .run => try runGame(out, arena, io, steam_root, app, targets, game_dir, timeout_s, keep),
        .stop => try runStop(out, arena, io, game_dir),
    }
}

test "mode names parse from the command line" {
    try std.testing.expectEqual(Mode.proxy, std.meta.stringToEnum(Mode, "proxy").?);
    try std.testing.expectEqual(Mode.hook, std.meta.stringToEnum(Mode, "hook").?);
    try std.testing.expectEqual(Mode.original, std.meta.stringToEnum(Mode, "original").?);
    try std.testing.expectEqual(Mode.@"self-load", std.meta.stringToEnum(Mode, "self-load").?);
    try std.testing.expectEqual(Mode.run, std.meta.stringToEnum(Mode, "run").?);
    try std.testing.expectEqual(@as(?Mode, null), std.meta.stringToEnum(Mode, "restore"));
}

test {
    _ = elf;
    _ = pe;
    _ = steam_control;
    _ = steam_devtools;
    _ = steam_lib;
    _ = vdf;
    _ = files;
    _ = install;
    _ = play;
    _ = log;
    _ = discovery;
}
