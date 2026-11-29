//! The `option`, `compat`, `run`, and `stop` modes: drive the game through Steam.

const std = @import("std");
const Io = std.Io;

const discovery = @import("discovery.zig");
const files = @import("files.zig");
const install = @import("install.zig");
const log = @import("log.zig");
const steam_control = @import("../steam_control.zig");
const steam_devtools = @import("../steam_devtools.zig");

const exists = files.exists;
const fail = files.fail;
const exeNames = install.exeNames;
const anyLogContains = log.anyLogContains;
const logPaths = log.logPaths;
const runLog = log.runLog;
const App = discovery.App;
const Target = discovery.Target;

pub fn runOption(out: *Io.Writer, arena: std.mem.Allocator, io: Io, steam_root: []const u8, app: App, option: []const u8) !void {
    const id = std.fmt.parseInt(u32, app.id, 10) catch return fail(out, "bad AppID {s}", .{app.id});
    if (try steam_devtools.open(arena, io, steam_devtools.default_port)) |opened| {
        var session = opened;
        defer session.close();
        session.setLaunchOptions(id, option) catch |e| return devToolsFailed(out, &session, e);
        const details = session.details(id) catch |e| return devToolsFailed(out, &session, e);
        if (!std.mem.eql(u8, details.launch_options, option)) {
            return fail(out, "Steam reports the launch option as '{s}'", .{details.launch_options});
        }
        try out.print("option   {s}  (set through Steam's UI)\n", .{if (option.len == 0) "(cleared)" else option});
        return;
    }
    try enableDevTools(out, arena, io, steam_root);
    return fail(out, "Steam's DevTools port is closed; restart Steam once to open it, then re-run", .{});
}

pub fn runCompat(out: *Io.Writer, arena: std.mem.Allocator, io: Io, steam_root: []const u8, app: App, tool: ?[]const u8) !void {
    const id = std.fmt.parseInt(u32, app.id, 10) catch return fail(out, "bad AppID {s}", .{app.id});
    if (try steam_devtools.open(arena, io, steam_devtools.default_port)) |opened| {
        var session = opened;
        defer session.close();
        session.setCompatTool(id, tool orelse "") catch |e| return devToolsFailed(out, &session, e);
        // Steam applies the tool a moment later, so read it back for a few seconds.
        var details: steam_devtools.AppDetails = undefined;
        for (0..10) |_| {
            details = session.details(id) catch |e| return devToolsFailed(out, &session, e);
            const done = if (tool) |name| std.mem.eql(u8, details.compat_tool, name) else details.compat_tool_forced != true;
            if (done) break;
            try io.sleep(.fromMilliseconds(500), .awake);
        } else return fail(out, "Steam still reports the tool '{s}'", .{details.compat_tool});
        if (tool) |name| {
            try out.print("compat   {s}  (set through Steam's UI)\n", .{name});
        } else {
            try out.print("compat   (game default)  (set through Steam's UI)\n", .{});
        }
        try out.print("\nSteam replaces the game's files with the other platform's build on the next start.\n", .{});
        return;
    }
    try enableDevTools(out, arena, io, steam_root);
    return fail(out, "Steam's DevTools port is closed; restart Steam once to open it, then re-run", .{});
}

/// Create the file that makes Steam open its DevTools port when it next starts. The restart
/// that follows opens the port, and later changes then need no restart.
fn enableDevTools(out: *Io.Writer, arena: std.mem.Allocator, io: Io, steam_root: []const u8) !void {
    const marker = try std.Io.Dir.path.join(arena, &.{ steam_root, steam_devtools.marker_file });
    if (!exists(io, marker)) {
        try Io.Dir.cwd().writeFile(io, .{ .sub_path = marker, .data = "" });
        try out.print("devtools created {s}: Steam opens its DevTools port on this start, so later changes need no restart\n", .{marker});
    } else {
        try out.print("devtools port {d} is closed; Steam opens it on this start\n", .{steam_devtools.default_port});
    }
}

fn devToolsFailed(out: *Io.Writer, session: *const steam_devtools.Session, err: anyerror) noreturn {
    fail(out, "Steam's UI rejected the change ({t}): {s}", .{ err, session.last_error });
}

/// Start the game through Steam, wait until smoke records an unlock decision, then report.
pub fn runGame(
    out: *Io.Writer,
    arena: std.mem.Allocator,
    io: Io,
    steam_root: []const u8,
    app: App,
    targets: []const Target,
    game_dir: []const u8,
    timeout_s: u32,
    keep: bool,
) !void {
    const exes = try exeNames(arena, io, game_dir);
    if ((try steam_control.gamePids(arena, io, game_dir, exes)).len != 0) {
        return fail(out, "the game is already running; stop it first: ./gametest {s} stop", .{app.id});
    }
    if (!try steam_control.steamRunning(arena, io)) try steam_control.startSteam(out, arena, io, steam_root);

    // A log left by an earlier run would answer the wait below at once.
    const logs = try logPaths(arena, targets, game_dir);
    for (logs) |path| Io.Dir.cwd().deleteFile(io, path) catch {};

    try out.print("launch   steam://rungameid/{s}\n", .{app.id});
    try out.flush();
    try steam_control.launch(arena, io, app.id);

    const pids = for (0..timeout_s) |_| {
        const found = try steam_control.gamePids(arena, io, game_dir, exes);
        if (found.len != 0) break found;
        try io.sleep(.fromSeconds(1), .awake);
    } else return fail(out, "the game did not start within {d} s; Steam may be updating it", .{timeout_s});
    try out.print("game     pid {d}", .{pids[0]});
    for (pids[1..]) |pid| try out.print(", {d}", .{pid});
    try out.print("\nwaiting  for smoke's first DLC decision (up to {d} s)\n", .{timeout_s});
    try out.flush();

    var decided = false;
    for (0..timeout_s / 2) |_| {
        if (try anyLogContains(arena, io, logs, "reported:")) {
            decided = true;
            break;
        }
        if ((try steam_control.gamePids(arena, io, game_dir, exes)).len == 0) break;
        try io.sleep(.fromSeconds(2), .awake);
    }
    // smoke logs a burst of decisions; give the rest a moment to land.
    if (decided) try io.sleep(.fromSeconds(5), .awake);

    const live = try steam_control.gamePids(arena, io, game_dir, exes);
    if (live.len == 0) try out.print("game     exited before smoke recorded a decision\n", .{});
    for (live[0..@min(live.len, 1)]) |pid| {
        try out.print("\nloaded\n", .{});
        for (try steam_control.mappedLibraries(arena, io, pid)) |lib| try out.print("         {s}\n", .{lib});
    }
    try out.print("\n", .{});
    try runLog(out, arena, io, targets, game_dir, .check);

    if (keep) {
        try out.print("game     left running; stop it with ./gametest {s} stop\n", .{app.id});
    } else if (live.len != 0) {
        try steam_control.stopPids(arena, io, live);
        try out.print("game     stopped\n", .{});
    }
}

pub fn runStop(out: *Io.Writer, arena: std.mem.Allocator, io: Io, game_dir: []const u8) !void {
    const pids = try steam_control.gamePids(arena, io, game_dir, try exeNames(arena, io, game_dir));
    if (pids.len == 0) {
        try out.print("game     not running\n", .{});
        return;
    }
    try steam_control.stopPids(arena, io, pids);
    try out.print("game     stopped {d} process(es)\n", .{pids.len});
}
