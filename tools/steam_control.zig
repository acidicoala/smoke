//! Start a running game through Steam, and find, inspect, and stop its processes — native, or
//! under Proton on a Linux host.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;

const is_windows = builtin.target.os.tag == .windows;
/// The Windows-host implementations, compiled only on Windows; every use sits behind a comptime
/// `is_windows` branch, so the module and its Win32 bindings are never analyzed on Linux.
const win = if (is_windows) @import("steam_control_windows.zig") else struct {};

/// A process id: the kernel pid on Linux, the Windows process id (a `DWORD`) on Windows.
pub const Pid = if (is_windows) u32 else std.posix.pid_t;

const max_config_bytes = 64 * 1024 * 1024;

/// The line Steam writes to `logs/connection_log.txt` once the account has signed in.
const signed_in_marker = "RecvMsgClientLogOnResponse() : processing complete";

// ─── the Steam client ───────────────────────────────────────────────────────

pub fn steamRunning(arena: std.mem.Allocator, io: Io) !bool {
    if (is_windows) return (try win.pidsNamed(arena, io, "steam.exe")).len != 0;
    return (try pidsNamed(arena, io, "steam")).len != 0;
}

/// Start Steam in the background, in a session of its own so that it outlives this tool, and
/// wait until it has signed in.
pub fn startSteam(out: *Io.Writer, arena: std.mem.Allocator, io: Io, steam_root: []const u8) !void {
    const log_path = try std.Io.Dir.path.join(arena, &.{ steam_root, "logs", "connection_log.txt" });
    const log_start = fileSize(io, log_path);

    try out.print("steam    starting\n", .{});
    try out.flush();
    // Not waited on: Steam runs until it is told to exit. On Linux `setsid` detaches it from this
    // tool's session; on Windows it is the Steam executable in the Steam folder.
    const argv: []const []const u8 = if (is_windows)
        &.{ try std.Io.Dir.path.join(arena, &.{ steam_root, "steam.exe" }), "-silent" }
    else
        &.{ "setsid", "steam", "-silent" };
    _ = try std.process.spawn(io, .{ .argv = argv, .stdin = .ignore, .stdout = .ignore, .stderr = .ignore });

    for (0..240) |_| {
        try io.sleep(.fromMilliseconds(500), .awake);
        if (try signedInSince(arena, io, log_path, log_start)) {
            try out.print("steam    signed in\n", .{});
            return;
        }
    }
    return error.SteamDidNotSignIn;
}

fn signedInSince(arena: std.mem.Allocator, io: Io, path: []const u8, start: u64) !bool {
    const bytes = Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(max_config_bytes)) catch return false;
    defer arena.free(bytes);
    // Steam may start a fresh log; then the whole file is new.
    const from = if (start <= bytes.len) start else 0;
    return std.mem.find(u8, bytes[from..], signed_in_marker) != null;
}

fn fileSize(io: Io, path: []const u8) u64 {
    const stat = Io.Dir.cwd().statFile(io, path, .{}) catch return 0;
    return stat.size;
}

/// Ask the running Steam to start app `app_id`, as a click on Play does. Steam applies the
/// launch option and the Steam Play tool, and it updates the game first if needed.
pub fn launch(arena: std.mem.Allocator, io: Io, app_id: []const u8) !void {
    if (is_windows) return win.launch(arena, io, app_id);
    const url = try arena.print("steam://rungameid/{s}", .{app_id});
    var child = try std.process.spawn(io, .{ .argv = &.{ "steam", url }, .stdin = .ignore, .stdout = .ignore, .stderr = .ignore });
    // Steam returns at once after it hands the URL to the running client.
    _ = child.wait(io) catch {};
}

// ─── game processes ─────────────────────────────────────────────────────────

/// The processes of the game installed in `game_dir`. A native process runs a file in the
/// folder. Under Proton, every process runs Wine's loader, so a process matches by name
/// instead: the kernel keeps the first 15 bytes of a name, such as `LongGameName.ex` for `LongGameName.exe`.
pub fn gamePids(arena: std.mem.Allocator, io: Io, game_dir: []const u8, exe_names: []const []const u8) ![]Pid {
    if (is_windows) return win.gamePids(arena, io, game_dir, exe_names);
    var found: std.ArrayList(std.posix.pid_t) = .empty;
    var proc = Io.Dir.cwd().openDir(io, "/proc", .{ .iterate = true }) catch return found.toOwnedSlice(arena);
    defer proc.close(io);
    var it = proc.iterate();
    while (try it.next(io)) |entry| {
        const pid = std.fmt.parseInt(std.posix.pid_t, entry.name, 10) catch continue;
        var link_buf: [4096]u8 = undefined;
        const link_path = try arena.print("/proc/{d}/exe", .{pid});
        if (Io.Dir.cwd().readLink(io, link_path, &link_buf)) |n| {
            if (inDir(link_buf[0..n], game_dir)) {
                try found.append(arena, pid);
                continue;
            }
        } else |_| {
            // The link is not readable (another user's process): match by name below.
        }
        const comm = try readComm(arena, io, pid) orelse continue;
        for (exe_names) |name| {
            if (std.mem.eql(u8, comm, name[0..@min(name.len, 15)])) {
                try found.append(arena, pid);
                break;
            }
        }
    }
    return found.toOwnedSlice(arena);
}

/// Every process whose name is exactly `comm`.
fn pidsNamed(arena: std.mem.Allocator, io: Io, comm: []const u8) ![]std.posix.pid_t {
    var found: std.ArrayList(std.posix.pid_t) = .empty;
    var proc = Io.Dir.cwd().openDir(io, "/proc", .{ .iterate = true }) catch return found.toOwnedSlice(arena);
    defer proc.close(io);
    var it = proc.iterate();
    while (try it.next(io)) |entry| {
        const pid = std.fmt.parseInt(std.posix.pid_t, entry.name, 10) catch continue;
        const name = try readComm(arena, io, pid) orelse continue;
        if (std.mem.eql(u8, name, comm)) try found.append(arena, pid);
    }
    return found.toOwnedSlice(arena);
}

fn readComm(arena: std.mem.Allocator, io: Io, pid: std.posix.pid_t) !?[]const u8 {
    var buf: [64]u8 = undefined;
    const path = try arena.print("/proc/{d}/comm", .{pid});
    const bytes = Io.Dir.cwd().readFile(io, path, &buf) catch return null;
    return try arena.dupe(u8, std.mem.trimEnd(u8, bytes, "\n"));
}

fn inDir(path: []const u8, dir: []const u8) bool {
    return path.len > dir.len and std.mem.startsWith(u8, path, dir) and path[dir.len] == '/';
}

/// Ask `pids` to exit, and kill those still running after 5 seconds.
pub fn stopPids(arena: std.mem.Allocator, io: Io, pids: []const Pid) !void {
    if (is_windows) return win.stopPids(arena, io, pids);
    for (pids) |pid| std.posix.kill(pid, .TERM) catch {};
    for (0..10) |_| {
        if (!try anyAlive(arena, io, pids)) return;
        try io.sleep(.fromMilliseconds(500), .awake);
    }
    for (pids) |pid| std.posix.kill(pid, .KILL) catch {};
}

fn anyAlive(arena: std.mem.Allocator, io: Io, pids: []const std.posix.pid_t) !bool {
    for (pids) |pid| {
        const path = try arena.print("/proc/{d}", .{pid});
        Io.Dir.cwd().access(io, path, .{}) catch continue;
        return true;
    }
    return false;
}

/// The libraries in `pid`'s memory that show how the run went: smoke, the Steamworks
/// libraries, Proton's steamclient bridge, and the Steam overlay.
pub fn mappedLibraries(arena: std.mem.Allocator, io: Io, pid: Pid) ![]const []const u8 {
    if (is_windows) return win.mappedLibraries(arena, io, pid);
    const path = try arena.print("/proc/{d}/maps", .{pid});
    // A file under /proc reports a size of 0, so read it as a stream to its end.
    const file = Io.Dir.cwd().openFile(io, path, .{}) catch return &.{};
    defer file.close(io);
    var buf: [4096]u8 = undefined;
    var reader = file.readerStreaming(io, &buf);
    const bytes = reader.interface.allocRemaining(arena, .limited(max_config_bytes)) catch return &.{};
    return librariesIn(arena, bytes);
}

fn librariesIn(arena: std.mem.Allocator, maps: []const u8) ![]const []const u8 {
    var found: std.ArrayList([]const u8) = .empty;
    var lines = std.mem.splitScalar(u8, maps, '\n');
    while (lines.next()) |line| {
        const file = mapsPath(line) orelse continue;
        const base = std.Io.Dir.path.basename(file);
        const wanted = for ([_][]const u8{ "smoke", "steam_api", "lsteamclient", "gameoverlayrenderer" }) |part| {
            if (std.ascii.findIgnoreCase(base, part) != null) break true;
        } else false;
        if (!wanted) continue;
        for (found.items) |f| {
            if (std.mem.eql(u8, f, file)) break;
        } else try found.append(arena, file);
    }
    return found.toOwnedSlice(arena);
}

/// The path at the end of a `/proc/<pid>/maps` line, which can hold spaces, or null.
fn mapsPath(line: []const u8) ?[]const u8 {
    var i: usize = 0;
    // Skip five fields: address, permissions, offset, device, inode.
    for (0..5) |_| {
        while (i < line.len and line[i] == ' ') i += 1;
        while (i < line.len and line[i] != ' ') i += 1;
    }
    const rest = std.mem.trim(u8, line[i..], " ");
    return if (std.mem.startsWith(u8, rest, "/")) rest else null;
}

// ─── tests ──────────────────────────────────────────────────────────────────

test "librariesIn reads paths with spaces and keeps each library once" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const maps =
        "76f20000-76f21000 r--p 00000000 00:2c 123 /home/u/Steam/steamapps/common/Example Game/steam_api.dll\n" ++
        "76f21000-76f99000 r-xp 00001000 00:2c 123 /home/u/Steam/steamapps/common/Example Game/steam_api.dll\n" ++
        "77000000-77001000 r--p 00000000 00:2c 124 /usr/lib/libc.so.6\n" ++
        "7f000000-7f001000 rw-p 00000000 00:00 0 [heap]\n" ++
        "78000000-78001000 r--p 00000000 00:2c 125 /home/u/Steam/ubuntu12_32/gameoverlayrenderer.so\n";
    const libs = try librariesIn(arena.allocator(), maps);
    try std.testing.expectEqual(@as(usize, 2), libs.len);
    try std.testing.expectEqualStrings("/home/u/Steam/steamapps/common/Example Game/steam_api.dll", libs[0]);
    try std.testing.expectEqualStrings("/home/u/Steam/ubuntu12_32/gameoverlayrenderer.so", libs[1]);
}

test "inDir needs a separator after the folder" {
    try std.testing.expect(inDir("/games/A/game.x86_64", "/games/A"));
    try std.testing.expect(!inDir("/games/AB/game.x86_64", "/games/A"));
    try std.testing.expect(!inDir("/games/A", "/games/A"));
}
